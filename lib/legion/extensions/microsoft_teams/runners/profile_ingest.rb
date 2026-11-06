# frozen_string_literal: true

require 'legion/json/helper'
require 'digest'
require 'legion/extensions/microsoft_teams/errors'
require 'legion/extensions/microsoft_teams/helpers/client'
require 'legion/extensions/microsoft_teams/helpers/permission_guard'
require 'legion/extensions/microsoft_teams/helpers/transform_definitions'
require 'legion/extensions/microsoft_teams/helpers/identities'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module ProfileIngest
          extend Legion::Extensions::Definitions
          include Legion::JSON::Helper
          include Helpers::Client
          include Helpers::PermissionGuard
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities
          extend self

          definition :full_ingest, mcp_exposed: false
          definition :ingest_self, mcp_exposed: false
          definition :ingest_people, mcp_exposed: false
          definition :ingest_conversations, mcp_exposed: false
          definition :ingest_teams_and_meetings, mcp_exposed: false
          definition :incremental_sync, mcp_exposed: false

          def full_ingest(token:, top_people: 10, message_depth: 50, **)
            log.debug("ProfileIngest#full_ingest top_people=#{top_people} message_depth=#{message_depth}")
            self_result = ingest_self(token: token)
            people_result = ingest_people(token: token, top: 25)
            people = people_result[:skipped] ? [] : (people_result[:people] || [])
            conv_result = ingest_conversations(token: token, people: people,
                                               top_people: top_people, message_depth: message_depth)
            teams_result = ingest_teams_and_meetings(token: token)

            { self: self_result, people: people_result, conversations: conv_result, teams: teams_result }
          rescue Errors::Throttled => e
            # Once Graph throttles us, the shared circuit is open and every
            # remaining stage would just raise Throttled(attempts: 0)
            # instantly — a burst of identical errors that ingests nothing.
            # Stop the fan-out at the first throttled stage and report it.
            log.warn('[microsoft_teams][profile_ingest] throttled mid-ingest; ' \
                     'aborting remaining stages (retry_after=' \
                     "#{e.retry_after_known? ? format('%.1f', e.retry_after) : 'unknown'} path=#{e.request})")
            { throttled: true, retry_after: e.retry_after, request: e.request }
          end

          def ingest_self(token:, **)
            conn = graph_connection(token: token, refresh: true)
            profile = conn.get('me').body

            presence = begin
              conn.get('me/presence').body
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: 'ProfileIngest#ingest_self presence') if defined?(handle_exception)
              {}
            end

            { profile: profile, presence: presence }
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: full_ingest logs the throttle once and aborts
          # the fan-out. A throttle is a fleet signal, not a per-stage error;
          # logging it here too would just duplicate the line per stage.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ProfileIngest#ingest_self')
            { error: e.message }
          end

          def ingest_people(token:, top: 25, **)
            return { skipped: true, reason: :permission_denied } if permission_denied?('/me/people')

            conn = graph_connection(token: token, refresh: true)
            resp = conn.get('me/people', { '$top' => top })

            if resp.respond_to?(:status) && resp.status == 403
              record_denial('/me/people', resp.body.dig('error', 'message') || 'Forbidden')
              return { skipped: true, reason: :permission_denied }
            end

            people = (resp.body || {}).fetch('value', [])
            people.sort_by! { |p| -(p.dig('scoredEmailAddresses', 0, 'relevanceScore') || 0) }

            { people: people, count: people.length }
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: full_ingest logs the throttle once and aborts
          # the fan-out. A throttle is a fleet signal, not a per-stage error;
          # logging it here too would just duplicate the line per stage.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ProfileIngest#ingest_people')
            { error: e.message, skipped: false }
          end

          def ingest_conversations(token:, people:, top_people: 10, message_depth: 50, **)
            conn = graph_connection(token: token, refresh: true)
            chats = (conn.get('me/chats', { '$top' => 50 }).body || {}).fetch('value', [])
            one_on_ones = chats.select { |c| c['chatType'] == 'oneOnOne' }

            email_to_chat = build_chat_member_index(conn: conn, chats: one_on_ones)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            collected = one_on_ones.first(top_people).filter_map do |chat|
              messages = fetch_new_messages(conn: conn, chat_id: chat['id'], depth: message_depth)
              { chat: chat, messages: messages } unless messages.empty?
            end
            ingested = 0
            collected.each do |entry|
              person = people.find do |candidate|
                email = candidate.dig('scoredEmailAddresses', 0, 'address')&.downcase
                email && email_to_chat[email] == entry[:chat]
              end || {}
              status = profile_project_conversation(**entry, person: person, reader: reader, token: token)
              ingested += 1 if status == 'completed'
            end

            { ingested: ingested, source_conversations: collected.length }
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: full_ingest logs the throttle once and aborts
          # the fan-out. A throttle is a fleet signal, not a per-stage error;
          # logging it here too would just duplicate the line per stage.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ProfileIngest#ingest_conversations')
            { error: e.message, ingested: ingested || 0 }
          end

          def ingest_teams_and_meetings(token:, **)
            conn = graph_connection(token: token, refresh: true)
            collected = profile_collect_teams_and_meetings(conn: conn)
            teams_count = collected[:teams].count do |entry|
              profile_project_team(**entry, token: token) == 'completed'
            end
            meetings_count = collected[:meetings].count do |meeting|
              profile_project_meeting(meeting: meeting, response: collected[:meetings_response], token: token) == 'completed'
            end
            { teams: teams_count, meetings: meetings_count,
              source_teams: collected[:teams].length, source_meetings: collected[:meetings].length }
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: full_ingest logs the throttle once and aborts
          # the fan-out. A throttle is a fleet signal, not a per-stage error;
          # logging it here too would just duplicate the line per stage.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ProfileIngest#ingest_teams_and_meetings')
            { error: e.message }
          end

          def incremental_sync(token:, top_people: 10, message_depth: 50, **)
            ingest_self(token: token)
            people_result = ingest_people(token: token, top: 25)
            people = people_result[:skipped] ? [] : (people_result[:people] || [])

            ingest_conversations(token: token, people: people,
                                 top_people: top_people, message_depth: message_depth)
          end

          CHAT_TYPE_PRIORITY = { 'oneOnOne' => 0, 'group' => 1, 'meeting' => 2 }.freeze

          private

          def profile_claim_conversation_messages(messages:, chat_id:, reader_key:, versions:)
            messages.select do |msg|
              next false unless msg['id'] && !msg['deletedDateTime']

              path = "/chats/#{URI.encode_uri_component(chat_id.to_s)}/messages/#{URI.encode_uri_component(msg['id'].to_s)}"
              source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: path)
              next false unless source[:success] && source[:source_path] == path &&
                                source.dig(:conversation, :external_id) == chat_id &&
                                source.dig(:conversation, :source_kind) == 'graph' && source.dig(:message, :raw) == msg

              claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
                reader_key: reader_key, source_key: "#{path}:#{source[:version]}", projection: 'conversation_summary'
              )
              versions[path] = source[:version] if claim[:success] && claim[:claimed]
            end
          end

          def profile_conversation_current?(reader:, token:, versions:)
            return false unless profile_projection_allowed?(reader: reader, token: token)

            versions.all? do |path, version|
              source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader[:reader_key], source_path: path)
              source[:success] && source[:version] == version
            end
          end

          def profile_project_conversation(chat:, messages:, person:, reader:, token:)
            versions = {}
            status = 'unknown'
            return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
            return unless defined?(Legion::Extensions::Transformer::Client) || defined?(Legion::LLM)
            return unless profile_projection_allowed?(reader: reader, token: token)

            messages = profile_claim_conversation_messages(messages: messages, chat_id: chat['id'],
                                                           reader_key: reader[:reader_key], versions: versions)
            return if messages.empty?

            extraction = extract_conversation(messages: messages, peer_name: person['displayName'])
            return unless extraction

            unless profile_conversation_current?(reader: reader, token: token, versions: versions)
              status = 'failed'
              return status
            end

            result = profile_publish_conversation(chat: chat, messages: messages, person: person,
                                                  reader_key: reader[:reader_key], versions: versions, extraction: extraction)
            status = profile_trace_status(result: result)
          rescue Errors::Throttled => e
            log.warn("ProfileIngest conversation collection throttled: #{e.message}")
            raise
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ProfileIngest#project_conversation')
            status
          ensure
            versions.each do |path, version|
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: reader[:reader_key], source_key: "#{path}:#{version}", projection: 'conversation_summary', status: status
              )
            end
          end

          def profile_publish_conversation(chat:, messages:, person:, reader_key:, versions:, extraction:)
            payload = { reader_key: reader_key, source_paths: versions.keys, peer: person['displayName'], chat_id: chat['id'],
                        summary: extraction, last_active: messages.first&.dig('createdDateTime') }
            tags = ['teams', 'conversation', "peer:#{person['displayName']}", "reader:#{reader_key}"] +
                   versions.flat_map { |path, version| ["source_path:#{path}", "source_version:#{path}=#{version}"] }
            memory_runner.store_trace(
              type: :episodic, content_payload: json_dump(payload), domain_tags: tags, confidence: 0.6, origin: :direct_experience
            )
          end

          def profile_collect_teams_and_meetings(conn:)
            collected = { teams: [], meetings: [] }
            unless permission_denied?('/me/joinedTeams')
              teams = (conn.get('me/joinedTeams').body || {}).fetch('value', [])
              teams.each do |team|
                response = conn.get("teams/#{URI.encode_uri_component(team['id'].to_s)}/members")
                collected[:teams] << { team: team, response: response } if response.headers['x-legion-source-persisted'] == 'true'
              rescue Errors::Throttled => e
                log.warn("ProfileIngest team collection throttled: #{e.message}")
                raise
              rescue StandardError => e
                handle_exception(e, level: :warn, operation: 'ProfileIngest#collect_team')
              end
            end
            unless permission_denied?('/me/onlineMeetings')
              response = conn.get('me/onlineMeetings')
              collected[:meetings_response] = response
              collected[:meetings] = (response.body || {}).fetch('value', []) if response.headers['x-legion-source-persisted'] == 'true'
            end
            collected
          end

          def profile_project_team(team:, response:, token:)
            status = 'unknown'
            return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return unless profile_projection_allowed?(reader: reader, token: token)

            members = (response.body || {}).fetch('value', [])
            path = "/teams/#{URI.encode_uri_component(team['id'].to_s)}/members"
            version = Digest::SHA256.hexdigest(json_dump(members))
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: reader.fetch(:reader_key), source_key: "#{path}:#{version}", projection: 'team_trace'
            )
            return unless claim[:success] && claim[:claimed]

            unless profile_response_current?(reader: reader, token: token, path: path, response: response)
              status = 'failed'
              return status
            end

            payload = { team: team['displayName'], member_count: members.length, members: members.map { |member| member['displayName'] },
                        reader_key: reader[:reader_key], source_paths: [path] }
            result = memory_runner.store_trace(
              type: :semantic, content_payload: json_dump(payload),
              domain_tags: ['teams', 'org', "team:#{team['displayName']}", "reader:#{reader[:reader_key]}", "source_path:#{path}"],
              confidence: 0.8, origin: :direct_experience
            )
            status = profile_trace_status(result: result)
          rescue Errors::Throttled => e
            log.warn("ProfileIngest team collection throttled: #{e.message}")
            raise
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ProfileIngest#project_team')
            status
          ensure
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: reader[:reader_key], source_key: "#{path}:#{version}", projection: 'team_trace', status: status
              )
            end
          end

          def profile_response_current?(reader:, token:, path:, response:)
            return false unless profile_projection_allowed?(reader: reader, token: token)

            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_response(
              reader_key: reader[:reader_key], source_path: path, body: response.body
            )
            source[:success]
          end

          def profile_project_meeting(meeting:, response:, token:)
            status = 'unknown'
            return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return unless profile_projection_allowed?(reader: reader, token: token)

            path = "/me/onlineMeetings/#{URI.encode_uri_component(meeting['id'].to_s)}"
            version = Digest::SHA256.hexdigest(json_dump(meeting))
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: reader.fetch(:reader_key), source_key: "#{path}:#{version}", projection: 'meeting_trace'
            )
            return unless claim[:success] && claim[:claimed]

            unless profile_response_current?(reader: reader, token: token, path: '/me/onlineMeetings', response: response)
              status = 'failed'
              return status
            end

            result = memory_runner.store_trace(
              type: :episodic, content_payload: json_dump(meeting.merge('reader_key' => reader[:reader_key], 'source_paths' => [path])),
              domain_tags: ['teams', 'meeting', "reader:#{reader[:reader_key]}", "source_path:#{path}"],
              confidence: 0.5, origin: :direct_experience
            )
            status = profile_trace_status(result: result)
          rescue Errors::Throttled => e
            log.warn("ProfileIngest meeting projection throttled: #{e.message}")
            raise
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ProfileIngest#project_meeting')
            status
          ensure
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: reader[:reader_key], source_key: "#{path}:#{version}", projection: 'meeting_trace', status: status
              )
            end
          end

          def profile_trace_status(result:)
            return 'unknown' unless result.is_a?(Hash)
            return 'failed' if result[:success] == false

            result[:trace_id].to_s.empty? ? 'unknown' : 'completed'
          end

          def profile_projection_allowed?(reader:, token:)
            current = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return false unless reader[:reader_key] && current[:reader_key] == reader[:reader_key]

            identity_reader_matches_process?(reader: current)
          end

          def build_chat_member_index(conn:, chats:)
            index = {}
            sorted = chats.sort_by { |c| CHAT_TYPE_PRIORITY[c['chatType']] || 99 }
            sorted.each do |chat|
              members = (conn.get("chats/#{URI.encode_uri_component(chat['id'].to_s)}/members").body || {}).fetch('value', [])
              members.each do |m|
                email = m['email']&.downcase
                index[email] = chat if email && !index.key?(email)
              end
            end
            index
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: propagate to full_ingest so the per-chat
          # fan-out stops on the first throttle; full_ingest logs it once.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ProfileIngest#build_chat_member_index')
            {}
          end

          def fetch_new_messages(conn:, chat_id:, depth: 50)
            params = { '$top' => depth, '$orderby' => 'createdDateTime desc' }

            resp = conn.get("chats/#{URI.encode_uri_component(chat_id.to_s)}/messages", params)

            unless (200..299).cover?(resp.status)
              error_code = resp.body&.dig('error', 'code')
              log.warn('[microsoft_teams][profile_ingest] fetch_new_messages non-2xx: ' \
                       "chat_id=#{chat_id} status=#{resp.status} error_code=#{error_code}")
              @fetch_failures = (@fetch_failures || 0) + 1
              return []
            end
            return [] unless resp.headers['x-legion-source-persisted'] == 'true'

            (resp.body || {}).fetch('value', [])
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: propagate to full_ingest so the per-chat
          # fan-out stops on the first throttle; full_ingest logs it once.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ProfileIngest#fetch_new_messages',
                             chat_id: chat_id)
            @fetch_failures = (@fetch_failures || 0) + 1
            []
          end

          def extract_conversation(messages:, peer_name:)
            return nil if messages.empty?

            definition = Helpers::TransformDefinitions.conversation_extract
            text = messages.map do |m|
              from = m.dig('from', 'user', 'displayName') || 'Unknown'
              "#{from}: #{m['body']&.dig('content') || ''}"
            end.join("\n")

            if defined?(Legion::Extensions::Transformer::Client)
              client = Legion::Extensions::Transformer::Client.new
              result = client.transform(
                payload:        text,
                transformation: definition[:prompt],
                schema:         definition[:schema],
                engine_options: definition[:engine_options] || {},
                name:           definition[:name]
              )
              result[:error] ? nil : (result[:result] || result)
            elsif defined?(Legion::LLM)
              llm_ask(message: "#{definition[:prompt]}\n\nConversation with #{peer_name}:\n#{text}")
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ProfileIngest#extract_conversation')
            nil
          end

          def memory_runner
            @memory_runner ||= begin
              runner = Object.new
              runner.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
              runner
            end
          end
        end
      end
    end
  end
end
