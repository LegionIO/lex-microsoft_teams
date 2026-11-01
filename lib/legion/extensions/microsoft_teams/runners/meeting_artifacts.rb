# frozen_string_literal: true

require 'legion/extensions/microsoft_teams/helpers/client'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module MeetingArtifacts
          extend Legion::Extensions::Definitions
          include Legion::Extensions::MicrosoftTeams::Helpers::Client

          def self.trigger_words
            %w[recording recordings whiteboard artifact artifacts]
          end

          definition :ingest_meetings,
                     desc:        'Collect durable meeting sources and publish authorized meeting projections',
                     mcp_exposed: false

          def ingest_meetings(token:, **)
            results = { meetings: 0, processed: 0, failed: 0, chunks: 0, skipped: 0, pages: 0, errors: [] }
            return results.merge(success: false, partial: true, error: 'token_unavailable') if token.to_s.empty?

            collection = meeting_collect_pages(token: token, results: results)
            results[:meetings] = collection.length
            collection.each_key do |meeting_id|
              meeting_absorb_source(token: token, meeting_id: meeting_id, results: results)
            end
            results.merge(success: results[:errors].empty?, partial: results[:errors].any?)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'MeetingArtifacts#ingest_meetings')
            results.merge(success: false, partial: true, error: e.message)
          end

          definition :list_meeting_artifacts,
                     desc:          'List artifacts (recordings, whiteboards) for an online meeting with pagination',
                     mcp_prefix:    'teams.list_meeting_artifacts',
                     mcp_category:  'teams_meetings',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { meeting_id: { type: 'string' },
                                                    top:        { type:        'integer',
                                                                  description: 'Artifacts per page (default 50)' },
                                                    max_pages:  { type:        'integer',
                                                                  description: 'Maximum pages to fetch (default 1)' } },
                                      required:   ['meeting_id'] },
                     trigger_words: %w[artifacts recordings whiteboards]

          def list_meeting_artifacts(meeting_id:, user_id: 'me', top: 50, max_pages: 1, **)
            params = { '$top' => top }
            conn = graph_connection(**)
            response = conn.get("#{user_path(user_id)}/onlineMeetings/#{URI.encode_uri_component(meeting_id.to_s)}/artifacts", params)
            body = response.body

            return { result: body } if max_pages <= 1

            all_values = Array(body['value'] || body[:value])
            next_link = body['@odata.nextLink'] || body[:'@odata.nextLink']
            pages_fetched = 1

            while next_link && pages_fetched < max_pages
              response = conn.get(next_link)
              page_body = response.body
              items = page_body['value'] || page_body[:value]
              all_values.concat(Array(items)) if items
              next_link = page_body['@odata.nextLink'] || page_body[:'@odata.nextLink']
              pages_fetched += 1
            end

            result = { '@odata.context' => body['@odata.context'] || body[:'@odata.context'],
                       'value'          => all_values }
            result['@odata.nextLink'] = next_link if next_link
            { result: result }
          end

          definition :get_meeting_artifact,
                     desc:          'Get a specific artifact from an online meeting',
                     mcp_prefix:    'teams.get_meeting_artifact',
                     mcp_category:  'teams_meetings',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { meeting_id:  { type: 'string' },
                                                    artifact_id: { type: 'string' } },
                                      required:   %w[meeting_id artifact_id] },
                     trigger_words: %w[artifact recording whiteboard download]

          def get_meeting_artifact(meeting_id:, artifact_id:, user_id: 'me', **)
            response = graph_connection(**).get(
              "#{user_path(user_id)}/onlineMeetings/#{URI.encode_uri_component(meeting_id.to_s)}/artifacts/#{URI.encode_uri_component(artifact_id.to_s)}"
            )
            { result: response.body }
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          private

          def meeting_collect_pages(token:, results:)
            meetings = {}
            configured = settings.fetch(:store, {})
            max_pages = configured.fetch(:max_pages) { Legion::Extensions::MicrosoftTeams.default_settings.dig(:store, :max_pages) }.to_i
            if max_pages < 1
              results[:errors] << 'meeting_page_limit_invalid'
              return meetings
            end

            conn = graph_connection(token: token, refresh: true)
            url = 'https://graph.microsoft.com/v1.0/me/onlineMeetings'
            visited = {}
            while url
              if visited[url]
                results[:errors] << 'meeting_page_cycle'
                break
              end
              if results[:pages] >= max_pages
                results[:errors] << 'meeting_collection_incomplete'
                break
              end
              visited[url] = true
              items = meeting_read_page(connection: conn, url: url, results: results)
              break unless items

              results[:pages] += 1
              items.each do |meeting|
                meeting_id = meeting.is_a?(Hash) ? (meeting['id'] || meeting[:id]) : nil
                if meeting_id.is_a?(String) && !meeting_id.empty?
                  meetings[meeting_id] = true
                else
                  results[:errors] << 'meeting_id_unavailable'
                end
              end
              url = results[:next_link]
              next unless url

              uri = URI.parse(url)
              next if uri.scheme == 'https' && uri.host == 'graph.microsoft.com' && uri.port == 443 && !uri.userinfo && !uri.fragment

              results[:errors] << 'meeting_page_origin_rejected'
              break
            end
            meetings
          rescue Legion::Extensions::MicrosoftTeams::Errors::Throttled => e
            handle_exception(e, level: :warn, operation: 'MeetingArtifacts#meeting_collect_pages')
            results[:throttled] = true
            results[:retry_after] = e.retry_after
            results[:errors] << 'meeting_collection_throttled'
            meetings
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'MeetingArtifacts#meeting_collect_pages')
            results[:errors] << 'meeting_collection_failed'
            meetings
          end

          def meeting_read_page(connection:, url:, results:)
            response = connection.get(url)
            body = response.body
            items = body.is_a?(Hash) ? (body['value'] || body[:value]) : nil
            unless response.success? && items.is_a?(Array) && !body['error'] && !body[:error]
              results[:errors] << 'meeting_page_failed'
              return
            end
            unless response.headers['x-legion-source-persisted'] == 'true'
              results[:errors] << 'meeting_page_not_persisted'
              return
            end

            results[:next_link] = body['@odata.nextLink'] || body[:'@odata.nextLink']
            items
          end

          def meeting_absorb_source(token:, meeting_id:, results:)
            outcome = Legion::Extensions::MicrosoftTeams::Absorbers::Meeting.new.absorb(context: { token: token, meeting_id: meeting_id })
            if outcome.is_a?(Hash)
              results[:chunks] += outcome[:chunks].to_i
              results[:skipped] += outcome[:skipped].to_i
            end
            if outcome.is_a?(Hash) && outcome[:success] == true && !outcome[:partial]
              results[:processed] += 1
            else
              results[:failed] += 1
              results[:errors] << { meeting_id: meeting_id, error: 'meeting_derivation_incomplete', outcome: outcome }
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'MeetingArtifacts#meeting_absorb_source', meeting_id: meeting_id)
            results[:failed] += 1
            results[:errors] << { meeting_id: meeting_id, error: e.message }
          end
        end
      end
    end
  end
end
