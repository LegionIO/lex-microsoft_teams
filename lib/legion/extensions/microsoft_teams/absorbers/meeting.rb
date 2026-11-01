# frozen_string_literal: true

require 'digest'
require 'legion/extensions/microsoft_teams/helpers/identities'

module Legion
  module Extensions
    module MicrosoftTeams
      module Absorbers
        class Meeting < Legion::Extensions::Absorbers::Base
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities

          pattern :url, 'teams.microsoft.com/l/meetup-join/*'
          pattern :url, '*.teams.microsoft.com/meet/*'
          pattern :url, 'teams.microsoft.com/l/chat/19:meeting_**'
          description 'Absorbs Teams meeting transcripts, AI insights, and participants into Apollo'

          def absorb(url: nil, context: {}, **)
            results = { chunks: 0, skipped: 0, errors: [] }
            @source_token = context[:token] || Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
            return results.merge(success: false, partial: true, error: 'token_unavailable') if @source_token.to_s.empty?

            log.debug("Meeting#absorb url=#{url.inspect}")
            report_progress(message: 'resolving meeting')
            meeting = resolve_meeting(url: url, meeting_id: context[:meeting_id])
            return results.merge(success: false, partial: true, error: 'could not resolve meeting') unless meeting.is_a?(Hash)

            @source_context = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(graph_token.to_s))
            results[:errors] << 'source_reader_unauthorized' unless identity_reader_matches_process?(reader: @source_context)

            subject    = meeting['subject'] || meeting[:subject] || 'untitled meeting'
            meeting_id = meeting['id'] || meeting[:id]
            return results.merge(success: false, partial: true, error: 'meeting has no id') if meeting_id.nil? || meeting_id.to_s.empty?

            results[:meeting_id] = meeting_id
            results[:subject] = subject
            results[:errors] << 'meeting_lookup_incomplete' if @meeting_lookup_incomplete

            ingest_transcript(meeting_id: meeting_id, subject: subject, results: results)
            ingest_ai_insights(meeting_id, subject, results)
            ingest_participants(meeting, subject, results)

            report_progress(message: 'done', percent: 100)
            log.info("Meeting#absorb complete meeting_id=#{meeting_id} subject=#{subject} chunks=#{results[:chunks]}")
            results.merge(success: results[:errors].empty?, partial: results[:errors].any?)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'Meeting#absorb', url: url)
            results.merge(success: false, partial: true, error: e.message)
          end

          private

          def meeting_source_evidence(source_path:, body:, kind:, external_id:)
            storage = Legion::Extensions::MicrosoftTeams::Runners::Storage
            reader = storage.reader_context(token_hash: Digest::SHA256.hexdigest(graph_token.to_s))
            return unless reader[:reader_key] == @source_context[:reader_key] && identity_reader_matches_process?(reader: reader)

            resources = storage.read_resources(reader_key: reader[:reader_key], kind: kind, external_id: external_id)
            return if resources[:error]

            persisted = Array(resources[:resources]).find do |resource|
              resource[:source_kind] == 'graph' && resource[:resource_path] == source_path && resource[:body] == body
            end
            return unless persisted

            { reader: reader, source_path: persisted[:resource_path], version: Digest::SHA256.hexdigest(json_dump(persisted[:body])) }
          end

          def project_meeting_source(source_path:, body:, kind:, external_id:, results:, payload:, raw: false)
            source = { source_path: source_path, body: body, kind: kind, external_id: external_id }
            evidence = meeting_source_evidence(**source)
            unless evidence
              results[:errors] << 'source_evidence_unavailable'
              return
            end

            storage = Legion::Extensions::MicrosoftTeams::Runners::Storage
            claim_key = { reader_key: evidence[:reader][:reader_key], source_key: "#{evidence[:source_path]}:#{evidence[:version]}",
                          projection: 'meeting_absorption' }
            claim = storage.claim_projection(**claim_key)
            unless claim[:success] == true && claim[:claimed] == true
              if claim[:success] == true && claim[:status] == 'completed'
                results[:skipped] += 1
              else
                results[:errors] << 'projection_unavailable_or_uncertain'
              end
              return
            end

            status = 'unknown'
            begin
              current = meeting_source_evidence(**source)
              unless current && current[:version] == evidence[:version]
                status = 'failed'
                results[:errors] << 'source_changed_or_unauthorized'
                return
              end

              payload = payload.merge(
                access_scope: 'private', scope: :local,
                tags: payload[:tags] + ["reader:#{claim_key[:reader_key]}", "source_path:#{current[:source_path]}",
                                        "source_version:#{current[:version]}"],
                metadata: (payload[:metadata] || {}).merge(current[:reader]).merge(
                  source_path: current[:source_path], source_version: current[:version],
                  source_paths: [current[:source_path]], source_versions: { current[:source_path] => current[:version] }
                )
              )
              outcome = raw ? absorb_raw(**payload) : absorb_to_knowledge(**payload, source_file: current[:source_path])
              if outcome.is_a?(Hash) && outcome[:success] == true
                status = 'completed'
                results[:chunks] += 1
              else
                status = 'failed' if outcome.is_a?(Hash) && outcome[:success] == false
                results[:errors] << 'projection_failed_or_uncertain'
              end
            ensure
              finished = storage.finish_projection(**claim_key, status: status)
              results[:errors] << 'projection_status_unavailable' unless finished[:success] == true
            end
          rescue StandardError => e
            results[:errors] << 'projection_failed_or_uncertain'
            handle_exception(e, level: :warn, operation: 'Meeting#project_meeting_source', source_path: source_path)
          end

          def meetings_runner
            @meetings_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Meetings)
          end

          def transcripts_runner
            @transcripts_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Transcripts)
          end

          def ai_insights_runner
            @ai_insights_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::AiInsights)
          end

          def graph_token
            @source_token
          end

          def resolve_meeting(url:, meeting_id: nil)
            log.debug("Meeting#resolve_meeting url=#{url.inspect}")
            @meeting_lookup_incomplete = false
            return meeting_resolve_by_id(meeting_id: meeting_id) unless meeting_id.nil?

            thread_id = extract_meeting_thread_id(url)
            if thread_id
              report_progress(message: 'resolving meeting from chat thread', percent: 5)
              return resolve_meeting_from_chat(thread_id)
            end

            report_progress(message: 'looking up meeting by join URL', percent: 5)
            resolve_meeting_by_join_url(url)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'Meeting#resolve_meeting', url: url)
            nil
          end

          def meeting_resolve_by_id(meeting_id:)
            return if meeting_id.to_s.empty?

            report_progress(message: 'looking up meeting by ID', percent: 5)
            response = meetings_runner.get_meeting(meeting_id: meeting_id, token: graph_token, refresh: true)
            return unless response.is_a?(Hash) && response[:success] != false && !response[:error]

            body = response[:result]
            return unless body.is_a?(Hash) && !body['error'] && !body[:error]
            return unless (body['id'] || body[:id]).to_s == meeting_id.to_s

            body
          end

          def extract_meeting_thread_id(url)
            uri = URI.parse(url)
            match = uri.path.match(%r{/l/chat/(19:meeting_[^/]+)})
            match&.[](1)
          rescue URI::InvalidURIError => e
            handle_exception(e, level: :warn, operation: 'Meeting#extract_meeting_thread_id', url: url)
            nil
          end

          def resolve_meeting_from_chat(thread_id)
            log.debug("Meeting#resolve_meeting_from_chat thread_id=#{thread_id}")
            chats_runner = Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Chats)
            response = chats_runner.get_chat(chat_id: thread_id, token: graph_token, refresh: true)
            body = response.is_a?(Hash) && response[:success] != false && !response[:error] ? response[:result] : nil
            return nil unless body.is_a?(Hash) && !body['error'] && !body[:error]

            join_url = body.dig('onlineMeetingInfo', 'joinWebUrl') ||
                       body.dig(:onlineMeetingInfo, :joinWebUrl)
            return resolve_meeting_by_join_url(join_url) if join_url

            log.warn("Chat #{thread_id} has no authoritative onlineMeetingInfo; retaining unresolved chat source")
            nil
          end

          def resolve_meeting_by_join_url(url)
            log.debug("Meeting#resolve_meeting_by_join_url url=#{url.inspect}")
            response = meetings_runner.get_meeting_by_join_url(join_url: url, token: graph_token, refresh: true)
            return nil unless response.is_a?(Hash) && response[:success] != false && !response[:error]

            body = response[:result]
            return nil unless body.is_a?(Hash) && !body['error'] && !body[:error]

            items = body['value'] || body[:value]
            return nil unless items.is_a?(Array) && !items.empty?

            @meeting_lookup_incomplete = !(body['@odata.nextLink'] || body[:'@odata.nextLink']).nil?

            items.first
          end

          def ingest_transcript(meeting_id:, subject:, results:)
            log.debug("Meeting#ingest_transcript meeting_id=#{meeting_id} subject=#{subject}")
            report_progress(message: 'fetching transcripts', percent: 20)
            items = meeting_transcript_items(meeting_id: meeting_id, results: results)
            return unless items

            items.each do |item|
              meeting_ingest_transcript_item(item: item, meeting_id: meeting_id, subject: subject, results: results)
            end
            log.info("Meeting#ingest_transcript stored #{results[:chunks]} transcript(s) for meeting_id=#{meeting_id}")
          rescue StandardError => e
            results[:errors] << 'transcripts_failed'
            handle_exception(e, level: :warn, operation: 'Meeting#ingest_transcript', meeting_id: meeting_id)
          end

          def meeting_transcript_items(meeting_id:, results:)
            response = transcripts_runner.list_transcripts(meeting_id: meeting_id, token: graph_token, refresh: true)
            body = response.is_a?(Hash) && response[:success] != false && !response[:error] ? response[:result] : nil
            items = body.is_a?(Hash) ? (body['value'] || body[:value]) : nil
            unless items.is_a?(Array) && !body['error'] && !body[:error]
              results[:errors] << 'transcripts_unavailable'
              return
            end
            results[:errors] << 'transcripts_incomplete' if body['@odata.nextLink'] || body[:'@odata.nextLink']
            items
          end

          def meeting_ingest_transcript_item(item:, meeting_id:, subject:, results:)
            transcript_id = item.is_a?(Hash) ? (item['id'] || item[:id]) : nil
            if transcript_id.nil? || transcript_id.to_s.empty?
              results[:errors] << 'transcript_id_unavailable'
              return
            end

            report_progress(message: "pulling transcript #{transcript_id}", percent: 40)
            response = transcripts_runner.get_transcript_content(meeting_id: meeting_id, transcript_id: transcript_id, format: :vtt,
                                                                 token: graph_token, refresh: true)
            vtt = response.is_a?(Hash) && response[:success] != false && !response[:error] ? response[:result] : nil
            unless vtt.is_a?(String) && !vtt.empty?
              results[:errors] << 'transcript_content_unavailable'
              return
            end

            meeting_path = "/me/onlineMeetings/#{URI.encode_uri_component(meeting_id.to_s)}"
            source_path = "#{meeting_path}/transcripts/#{URI.encode_uri_component(transcript_id.to_s)}/content"
            project_meeting_source(
              source_path: source_path, body: vtt, kind: 'transcript', external_id: transcript_id, results: results,
              payload: { content: vtt, tags: ['meeting', 'transcript', subject],
                         heading: "Transcript: #{subject}", content_type: 'meeting_transcript' }
            )
          rescue StandardError => e
            results[:errors] << 'transcript_content_failed'
            handle_exception(e, level: :warn, operation: 'Meeting#ingest_transcript', meeting_id: meeting_id, transcript_id: transcript_id)
          end

          def ingest_ai_insights(meeting_id, subject, results)
            log.debug("Meeting#ingest_ai_insights meeting_id=#{meeting_id}")
            report_progress(message: 'fetching AI insights', percent: 60)
            insights = ai_insights_runner.list_meeting_ai_insights(meeting_id: meeting_id, token: graph_token, refresh: true)
            body = insights.is_a?(Hash) && insights[:success] != false && !insights[:error] ? insights[:result] : nil
            items = body.is_a?(Hash) ? (body['value'] || body[:value]) : nil
            unless items.is_a?(Array) && !body['error'] && !body[:error]
              results[:errors] << 'insights_unavailable'
              return
            end
            results[:errors] << 'insights_incomplete' if body['@odata.nextLink'] || body[:'@odata.nextLink']

            items.each { |item| absorb_insight_item(item, meeting_id, subject, results) }
            log.info("Meeting#ingest_ai_insights processed #{items.length} insight(s) for meeting_id=#{meeting_id}")
          rescue StandardError => e
            results[:errors] << 'insights_failed'
            handle_exception(e, level: :warn, operation: 'Meeting#ingest_ai_insights', meeting_id: meeting_id)
          end

          def absorb_insight_item(item, meeting_id, subject, results)
            insight_id = item.is_a?(Hash) ? (item['id'] || item[:id]) : nil
            if insight_id.nil? || insight_id.to_s.empty?
              results[:errors] << 'insight_id_unavailable'
              return
            end

            source_path = "/me/onlineMeetings/#{URI.encode_uri_component(meeting_id.to_s)}/aiInsights/#{URI.encode_uri_component(insight_id.to_s)}"
            project_meeting_source(
              source_path: source_path, body: item, kind: 'meeting_insight', external_id: insight_id, results: results,
              payload: { content: json_dump(item), tags: ['meeting', 'ai-insight', subject],
                         heading: "AI Insight: #{subject}", content_type: 'meeting_insight' }
            )
          end

          def ingest_participants(meeting, subject, results)
            log.debug("Meeting#ingest_participants subject=#{subject}")
            report_progress(message: 'recording participants', percent: 80)
            participants = meeting.dig('participants', 'attendees') || meeting.dig(:participants, :attendees)
            return unless participants.is_a?(Array) && participants.any?

            names = participants.filter_map do |p|
              p.dig('identity', 'user', 'displayName') || p.dig(:identity, :user, :displayName)
            end
            return if names.empty?

            meeting_id = meeting['id'] || meeting[:id]
            source_path = "/me/onlineMeetings/#{URI.encode_uri_component(meeting_id.to_s)}"
            project_meeting_source(
              source_path: source_path, body: meeting, kind: 'meeting', external_id: meeting_id, results: results, raw: true,
              payload: { content: "Meeting participants for '#{subject}': #{names.join(', ')}",
                         tags: ['meeting', 'participants', subject], content_type: 'meeting_participants',
                         metadata: { meeting_id: meeting_id, participant_count: names.length } }
            )
          rescue StandardError => e
            results[:errors] << 'participants_failed'
            handle_exception(e, level: :warn, operation: 'Meeting#ingest_participants', subject: subject)
          end
        end
      end
    end
  end
end
