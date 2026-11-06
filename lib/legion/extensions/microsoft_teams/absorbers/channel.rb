# frozen_string_literal: true

require 'digest'
require 'legion/extensions/microsoft_teams/helpers/identities'

module Legion
  module Extensions
    module MicrosoftTeams
      module Absorbers
        class Channel < Legion::Extensions::Absorbers::Base
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities

          pattern :url, 'teams.microsoft.com/l/channel/*'
          pattern :url, 'teams.microsoft.com/l/message/*'
          description 'Absorbs a Teams channel thread (messages, replies, members) into Apollo'

          def absorb(url: nil, context: {}, **)
            @source_token = context[:token] || Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
            ids = extract_ids(url)
            return { success: false, error: 'could not extract team/channel ids from url' } unless ids

            channel = channels_runner.get_channel(team_id: ids[:team_id], channel_id: ids[:channel_id], token: @source_token, refresh: true)[:result]
            @source_context = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(@source_token.to_s))
            results = ids.merge(chunks: 0, skipped: 0, errors: [])
            results[:errors] << 'channel_metadata_unavailable' unless channel.is_a?(Hash) && !channel['error'] && !channel[:error]
            results[:errors] << 'source_reader_unauthorized' unless identity_reader_matches_process?(reader: @source_context)
            path = "/teams/#{URI.encode_uri_component(ids[:team_id])}/channels/#{URI.encode_uri_component(ids[:channel_id])}"

            ingest_messages(ids: ids, path: path, results: results)
            ingest_members(ids: ids, path: path, results: results)
            results.merge(success: results[:errors].empty?, partial: results[:errors].any?)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'Channel#absorb', url: url)
            { success: false, partial: true, error: e.message }
          end

          private

          def channels_runner
            @channels_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Channels)
          end

          def channel_messages_runner
            @channel_messages_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::ChannelMessages)
          end

          def extract_ids(url)
            return unless url.is_a?(String)

            uri = URI.parse(url)
            params = URI.decode_www_form(uri.query.to_s).to_h
            team_id = params['groupId'] || params['groupid']
            parts = uri.path.split('/')
            return unless team_id && parts[3]

            { team_id: team_id, channel_id: URI.decode_uri_component(parts[3]),
              message_id: (URI.decode_uri_component(parts[4]) if parts[2] == 'message' && parts[4]) }
          end

          def ingest_messages(ids:, path:, results:)
            args = ids.slice(:team_id, :channel_id).merge(token: @source_token, refresh: true)
            if ids[:message_id]
              response = channel_messages_runner.get_channel_message(**args, message_id: ids[:message_id])
              body = response.is_a?(Hash) ? response[:result] : nil
              items = [body] if body.is_a?(Hash) && body['id'] && !body['error']
            else
              response = channel_messages_runner.list_channel_messages(**args, top: 50)
              body = response.is_a?(Hash) ? response[:result] : nil
              items = body['value'] if body.is_a?(Hash) && !body['error']
              results[:errors] << 'messages_incomplete' if body.is_a?(Hash) && body['@odata.nextLink']
            end
            unless items.is_a?(Array)
              results[:errors] << 'messages_unavailable'
              return
            end

            items.reverse_each do |message|
              ingest_thread(message: message, args: args, path: path, results: results)
            end
          rescue StandardError => e
            results[:errors] << 'messages_failed'
            handle_exception(e, level: :warn, operation: 'Channel#ingest_messages')
          end

          def ingest_thread(message:, args:, path:, results:)
            return if message['deletedDateTime']

            message_id = message['id']
            unless message_id && !message_id.empty?
              results[:errors] << 'message_id_unavailable'
              return
            end
            source_path = "#{path}/messages/#{URI.encode_uri_component(message_id)}"
            sources = [{ source_path: source_path, body: message }]
            response = channel_messages_runner.list_channel_message_replies(**args, message_id: message_id, top: 50)
            body = response.is_a?(Hash) ? response[:result] : nil
            if body.is_a?(Hash) && body['value'].is_a?(Array) && !body['error']
              results[:errors] << 'replies_incomplete' if body['@odata.nextLink']
              body['value'].each do |reply|
                next if reply['deletedDateTime']

                sources << { source_path: "#{source_path}/replies/#{URI.encode_uri_component(reply['id'].to_s)}", body: reply }
              end
            else
              results[:errors] << 'replies_unavailable'
            end
            project_sources(sources: sources, members: false, results: results, content_type: 'teams_channel_thread')
          rescue StandardError => e
            results[:errors] << 'thread_failed'
            handle_exception(e, level: :warn, operation: 'Channel#ingest_thread')
          end

          def ingest_members(ids:, path:, results:)
            response = channels_runner.list_channel_members(**ids.slice(:team_id, :channel_id), token: @source_token, refresh: true)
            body = response.is_a?(Hash) ? response[:result] : nil
            unless body.is_a?(Hash) && body['value'].is_a?(Array) && !body['error']
              results[:errors] << 'members_unavailable'
              return
            end
            results[:errors] << 'members_incomplete' if body['@odata.nextLink']
            return if body['value'].empty?

            project_sources(sources: [{ source_path: "#{path}/members", body: body }], members: true,
                            results: results, content_type: 'teams_channel_members')
          rescue StandardError => e
            results[:errors] << 'members_failed'
            handle_exception(e, level: :warn, operation: 'Channel#ingest_members')
          end

          def project_sources(sources:, members:, results:, content_type:)
            proof = channel_source_evidence(sources: sources, members: members, results: results)
            return unless proof

            claim_key = { reader_key: proof[:reader][:reader_key],
                          source_key: Digest::SHA256.hexdigest(json_dump(proof[:versions].sort)),
                          projection: "channel_absorption:#{content_type}" }
            return unless channel_claim_projection(claim_key: claim_key, results: results)

            # The durable claim stays consumed even if Apollo raises after publishing.
            status = 'unknown'
            error = nil
            begin
              current = channel_source_evidence(sources: sources, members: members, results: results)
              unless current && current[:evidence] == proof[:evidence] && current[:reader].except(:expires_at) == proof[:reader].except(:expires_at)
                status = 'failed'
                results[:errors] << 'source_changed_or_unauthorized'
                return
              end

              outcome = channel_publish_sources(proof: current, members: members, content_type: content_type)
              completed = outcome.is_a?(Hash) && outcome[:success] == true
              status = completed ? 'completed' : 'unknown'
              status = 'failed' if outcome.is_a?(Hash) && outcome[:success] == false
            rescue StandardError => e
              error = e.class.name
              raise
            ensure
              channel_finish_projection(claim_key: claim_key, status: status, results: results, error: error)
            end
            completed ? results[:chunks] += 1 : results[:errors] << 'projection_failed_or_uncertain'
          rescue StandardError => e
            results[:errors] << 'projection_failed_or_uncertain'
            handle_exception(e, level: :warn, operation: 'Channel#project_sources')
          end

          def channel_source_evidence(sources:, members:, results:)
            storage = Legion::Extensions::MicrosoftTeams::Runners::Storage
            reader = storage.reader_context(token_hash: Digest::SHA256.hexdigest(@source_token.to_s))
            unless reader[:reader_key] == @source_context[:reader_key] && identity_reader_matches_process?(reader: reader)
              results[:errors] << 'source_reader_unauthorized'
              return
            end

            evidence = sources.map { |source| channel_source_proof(source: source, members: members, reader_key: reader[:reader_key]) }
            if evidence.any?(&:nil?)
              results[:errors] << 'source_evidence_unavailable'
              return
            end

            { reader: reader, evidence: evidence, versions: evidence.to_h { |source| [source[:source_path], source[:version]] } }
          end

          def channel_source_proof(source:, members:, reader_key:)
            storage = Legion::Extensions::MicrosoftTeams::Runners::Storage
            if members
              snapshot = storage.source_response(reader_key: reader_key, source_path: source[:source_path], body: source[:body])
              return unless snapshot[:success]

              source.merge(source_path: snapshot[:source_path], version: snapshot[:version])
            else
              persisted = storage.source_message(reader_key: reader_key, source_path: source[:source_path])
              return unless persisted[:success] && persisted.dig(:conversation, :source_kind) == 'graph' &&
                            persisted.dig(:message, :raw) == source[:body]

              { source_path: persisted[:source_path], version: persisted[:version], body: persisted.dig(:message, :raw) }
            end
          end

          def channel_claim_projection(claim_key:, results:)
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(**claim_key)
            return true if claim[:success] && claim[:claimed]

            if claim[:success] && claim[:status] == 'completed'
              results[:skipped] += 1
            else
              results[:errors] << 'projection_unavailable_or_uncertain'
            end
            false
          end

          def channel_publish_sources(proof:, members:, content_type:)
            reader = proof[:reader]
            versions = proof[:versions]
            paths = proof[:evidence].map { |source| source[:source_path] }
            payload = { content: json_dump(proof[:evidence].map { |source| source[:body] }),
                        tags: ['teams', 'channel', "reader:#{reader[:reader_key]}"] + paths.map { |path| "source_path:#{path}" } +
                              versions.map { |path, version| "source_version:#{path}=#{version}" },
                        content_type: content_type, access_scope: 'private', scope: :local,
                        metadata: reader.merge(source_paths: paths, source_versions: versions) }
            if members
              absorb_raw(**payload)
            else
              absorb_to_knowledge(**payload, source_file: paths.first, heading: 'Teams channel messages')
            end
          end

          def channel_finish_projection(claim_key:, status:, results:, error:)
            finished = Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(**claim_key, status: status, error: error)
            results[:errors] << 'projection_status_unavailable' unless finished[:success]
          end
        end
      end
    end
  end
end
