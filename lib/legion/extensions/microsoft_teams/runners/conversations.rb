# frozen_string_literal: true

require 'digest'
require 'time'
require 'uri'
require 'legion/extensions/microsoft_teams/errors'
require 'legion/extensions/microsoft_teams/helpers/client'
require 'legion/extensions/microsoft_teams/runners/storage'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module Conversations
          extend self
          extend Legion::Extensions::Definitions
          include Legion::Extensions::MicrosoftTeams::Helpers::Client

          SCOPES = { 'direct' => 'oneOnOne', 'group' => 'group', 'meeting' => 'meeting', 'channel' => 'channel', 'all' => nil }.freeze

          DENIAL_ERRORS = %i[authentication_required access_denied].freeze

          definition :find_people,
                     desc:          'Find people by name or email among accessible Teams participants; returns ambiguity and directory coverage',
                     mcp_prefix:    'teams.find_people',
                     mcp_category:  'teams_chat',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { person:  { type: 'string', description: 'Name or email of a participant' },
                                                    refresh: { type: 'boolean', description: 'Refresh Microsoft source records' } },
                                      required:   ['person'] },
                     trigger_words: %w[people person participant]

          def find_people(person:, refresh: false, token: nil, **)
            return { success: false, status: :invalid_person, error: :invalid_person } if person.to_s.strip.empty?

            reader = conv_reader_context(token: token, refresh: refresh)
            lookup = conv_lookup_people(person: person, reader: reader, refresh: refresh, channels: true)
            conv_people_result(lookup: lookup)
          rescue StandardError => e
            conv_failure_result(error: e)
          end

          definition :get_recent_conversation,
                     desc:          'Retrieve the newest accessible conversation with a named person, including both speakers, thread context, and sources',
                     mcp_prefix:    'teams.get_recent_conversation',
                     mcp_category:  'teams_chat',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { person:  { type: 'string', description: 'Participant name or email; ambiguous names return candidates' },
                                                    scope:   { type: 'string', enum: SCOPES.keys, description: 'Conversation scope (default direct)' },
                                                    limit:   { type: 'integer', minimum: 1, description: 'Maximum recent messages (default 50)' },
                                                    refresh: { type: 'boolean', description: 'Refresh Microsoft source records' } },
                                      required:   ['person'] },
                     trigger_words: %w[conversation recent latest exchange]

          def get_recent_conversation(person:, scope: 'direct', limit: 50, refresh: false, token: nil, **)
            return { success: false, status: :invalid_person, error: :invalid_person } if person.to_s.strip.empty?
            return { success: false, status: :invalid_scope, error: :invalid_scope, scopes: SCOPES.keys } unless SCOPES.key?(scope.to_s)
            return { success: false, status: :invalid_limit, error: :invalid_limit } unless limit.is_a?(Integer) && limit.positive?

            reader = conv_reader_context(token: token, refresh: refresh)
            lookup = conv_lookup_people(person: person, reader: reader, refresh: refresh, channels: %w[channel all].include?(scope.to_s))
            resolution = conv_people_result(lookup: lookup)
            return resolution unless resolution[:success]

            candidate = resolution[:people].first
            return resolution.merge(success: false, status: :unresolved_identity, error: :unresolved_identity) unless candidate[:identity_id]

            conversations = candidate[:conversations].select { |conversation| SCOPES[scope.to_s].nil? || conversation[:kind] == SCOPES[scope.to_s] }
            return resolution.merge(success: false, status: :not_found, error: :no_conversation_in_scope, scope: scope) if conversations.empty?

            maximum = conv_setting(name: :max_messages, default: 200)
            snapshots = conversations.map do |conversation|
              snapshot = conv_conversation_messages(reader: reader, conversation: conversation, refresh: refresh, limit: maximum)
              if conversation[:kind] == 'meeting'
                snapshot[:meeting_context] = conv_meeting_context(reader: reader, conversation: conversation, refresh: refresh, limit: maximum)
              end
              snapshot
            end
            conv_recent_result(person: candidate, scope: scope, snapshots: snapshots, limit: [limit, maximum].min,
                               directory_coverage: lookup[:coverage])
          rescue StandardError => e
            conv_failure_result(error: e)
          end

          private

          def conv_reader_context(token:, refresh:)
            connection = token ? graph_connection(token: token, refresh: refresh) : graph_connection(refresh: refresh)
            effective_token = connection.headers['Authorization'].to_s[/\ABearer\s+(.+)\z/i, 1]
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :authentication_required) if effective_token.to_s.empty?

            response = connection.get('me')
            conv_check_response(response: response, resource_path: 'me')
            unless response.body.is_a?(Hash) && response.body['id']
              raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :delegated_reader_required)
            end

            context = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(effective_token))
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable) unless context[:reader_key]

            context.merge(connection: connection)
          end

          def conv_lookup_people(person:, reader:, refresh:, channels:)
            found = Legion::Extensions::MicrosoftTeams::Runners::Storage.find_people(reader_key: reader[:reader_key], query: person)
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable) if found[:error] || found[:success] == false

            coverage = { complete: found[:complete] == true, resources: [] }
            if refresh || !found[:complete] || channels
              chat_coverage = conv_chat_directory(reader: reader)
              channel_coverage = channels ? conv_channel_directory(reader: reader) : { complete: true, resources: [] }
              coverage = { complete:  chat_coverage[:complete] && channel_coverage[:complete],
                           resources: chat_coverage[:resources] + channel_coverage[:resources] }
              found = Legion::Extensions::MicrosoftTeams::Runners::Storage.find_people(reader_key: reader[:reader_key], query: person)
              raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable) if found[:error] || found[:success] == false

              coverage[:complete] &&= found[:complete] == true
            end

            candidates = Array(found[:people]).map do |candidate|
              conversations = if candidate[:identity_id]
                                Legion::Extensions::MicrosoftTeams::Runners::Storage.find_conversations(
                                  reader_key: reader[:reader_key], identity_id: candidate[:identity_id]
                                )
                              else
                                { conversations: [] }
                              end
              if conversations[:error] || conversations[:success] == false
                raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable)
              end

              candidate.merge(conversations: Array(conversations[:conversations]))
            end
            { people: candidates, coverage: coverage }
          end

          def conv_people_result(lookup:)
            people = lookup[:people]
            coverage = lookup[:coverage]
            denial = coverage[:resources].find { |resource| DENIAL_ERRORS.include?(resource[:error]) }
            status = if denial
                       denial[:error]
                     elsif people.size > 1
                       :ambiguous
                     elsif !coverage[:complete]
                       :incomplete
                     elsif people.empty?
                       :not_found
                     else
                       :ok
                     end
            result = { success: status == :ok, status: status, people: people, candidates: people, coverage: coverage }
            return result if status == :ok

            result[:error] = status
            result[:action] = case status
                              when :ambiguous then 'Choose a candidate by their full email address.'
                              when :incomplete then 'Complete the listed directory pages or restore access before resolving a unique person.'
                              when :authentication_required then 'Authenticate a delegated Teams reader and retry.'
                              when :access_denied then 'Grant the reader access to the listed Teams resources and retry.'
                              else 'Use the participant name or email from an accessible Teams conversation.'
                              end
            result
          end

          def conv_chat_directory(reader:)
            chats = conv_collect(reader: reader, path: 'me/chats', params: { '$top' => 50 })
            resources = [chats.except(:items)]
            chats[:items].uniq { |chat| chat['id'] }.each do |chat|
              unless chat['id']
                resources << { complete: false, error: :missing_source_id, resource_path: 'me/chats' }
                next
              end

              members = conv_collect(reader: reader, path: "chats/#{conv_segment(value: chat['id'])}/members")
              resources << members.except(:items)
            end
            complete = resources.all? { |resource| resource[:complete] }
            conv_record_sync(reader: reader, path: 'conversations/directory/chats', complete: complete,
                             error: complete ? nil : :incomplete_memberships, resource_paths: resources.map { |resource| resource[:resource_path] })
            { complete: complete, resources: resources }
          end

          def conv_channel_directory(reader:)
            teams = conv_collect(reader: reader, path: 'me/joinedTeams')
            resources = [teams.except(:items)]
            teams[:items].uniq { |team| team['id'] }.each do |team|
              unless team['id']
                resources << { complete: false, error: :missing_source_id, resource_path: 'me/joinedTeams' }
                next
              end

              path = "teams/#{conv_segment(value: team['id'])}/allChannels"
              channels = conv_collect(reader: reader, path: path)
              resources << channels.except(:items)
              channels[:items].uniq { |channel| channel['id'] }.each do |channel|
                unless channel['id']
                  resources << { complete: false, error: :missing_source_id, resource_path: path }
                  next
                end

                members = conv_collect(reader: reader,
                                       path:   "teams/#{conv_segment(value: team['id'])}/channels/#{conv_segment(value: channel['id'])}/allMembers")
                resources << members.except(:items)
              end
            end
            complete = resources.all? { |resource| resource[:complete] }
            conv_record_sync(reader: reader, path: 'conversations/directory/channels', complete: complete,
                             error: complete ? nil : :incomplete_memberships, resource_paths: resources.map { |resource| resource[:resource_path] })
            { complete: complete, resources: resources }
          end

          def conv_conversation_messages(reader:, conversation:, refresh:, limit:)
            result = conv_stored_messages(reader: reader, conversation: conversation, limit: limit)
            coverage = result[:coverage] || {}
            if refresh || coverage[:stale] != false || !coverage[:complete]
              fetched, resources = conv_refresh_messages(reader: reader, conversation: conversation)
              if resources.any? { |resource| DENIAL_ERRORS.include?(resource[:error]) }
                return { conversation: conversation, messages: [], coverage: { complete: false, latest_complete: false, resources: resources } }
              end

              result = conv_stored_messages(reader: reader, conversation: conversation, limit: limit)
              coverage = (result[:coverage] || {}).merge(resources: resources)
              coverage[:complete] &&= resources.all? { |resource| resource[:complete] }
              coverage[:latest_complete] = if conversation[:kind] == 'channel'
                                             coverage[:complete] && coverage[:stale] == false
                                           else
                                             fetched[:pages].positive? && !fetched[:error]
                                           end
            else
              coverage = coverage.merge(latest_complete: true)
            end
            { conversation: conversation, messages: Array(result[:messages]), coverage: coverage }
          end

          def conv_stored_messages(reader:, conversation:, limit:)
            result = Legion::Extensions::MicrosoftTeams::Runners::Storage.read_messages(
              reader_key: reader[:reader_key], conversation_id: conversation[:id], limit: limit
            )
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable) if result[:error] || result[:success] == false

            result
          end

          def conv_refresh_messages(reader:, conversation:)
            path = if conversation[:kind] == 'channel'
                     raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :unresolved_conversation) unless conversation[:team_id]

                     "teams/#{conv_segment(value: conversation[:team_id])}/channels/#{conv_segment(value: conversation[:external_id])}/messages"
                   else
                     "chats/#{conv_segment(value: conversation[:external_id])}/messages"
                   end
            params = { '$top' => 50 }
            params['$orderby'] = 'createdDateTime desc' unless conversation[:kind] == 'channel'
            fetched = conv_collect(reader: reader, path: path, params: params)
            resources = [fetched.except(:items)]
            if conversation[:kind] == 'channel'
              fetched[:items].each do |message|
                unless message['id']
                  resources << { complete: false, error: :missing_source_id, resource_path: path }
                  next
                end

                replies = conv_collect(reader: reader, path: "#{path}/#{conv_segment(value: message['id'])}/replies", params: { '$top' => 50 })
                resources << replies.except(:items)
              end
            end
            [fetched, resources]
          end

          def conv_meeting_context(reader:, conversation:, refresh:, limit:)
            stored = conv_stored_resources(reader: reader, conversation: conversation, kind: 'transcript')
            coverage = (stored[:coverage] || {}).dup
            if refresh || !coverage[:complete] || coverage[:stale] != false
              meetings, resources = conv_discover_meetings(reader: reader, conversation: conversation)
              resources.concat(conv_refresh_transcripts(reader: reader, meetings: meetings))
              stored = conv_stored_resources(reader: reader, conversation: conversation, kind: 'transcript')
              coverage = (stored[:coverage] || {}).merge(resources: resources)
              coverage[:complete] = !meetings.empty? && resources.all? { |resource| resource[:complete] } && coverage[:complete]
              coverage[:reason] = :meeting_link_unavailable if meetings.empty?
            end
            artifacts = Array(stored[:resources]).map do |resource|
              conv_transcript_artifact(reader: reader, resource: resource, limit: limit)
            end
            coverage[:text_complete] = artifacts.group_by { |artifact| [artifact[:parent_id], artifact[:external_id]] }
                                                .all? { |_transcript, representations| representations.any? { |artifact| artifact[:format_supported] } }
            coverage[:complete] &&= coverage[:text_complete]
            { conversation_id: conversation[:id], source_type: :meeting_transcript, artifacts: artifacts, coverage: coverage,
              person_speech_verified: false, speaker_identity_policy: :unresolved_unless_source_verified }
          end

          def conv_stored_resources(reader:, conversation:, kind:)
            stored = Legion::Extensions::MicrosoftTeams::Runners::Storage.read_resources(
              reader_key: reader[:reader_key], conversation_id: conversation[:id], kind: kind
            )
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable) if stored[:error] || stored[:success] == false

            stored
          end

          def conv_discover_meetings(reader:, conversation:)
            meetings = conv_stored_resources(reader: reader, conversation: conversation, kind: 'meeting')
            resources = []
            if Array(meetings[:resources]).empty?
              response = reader[:connection].get("chats/#{conv_segment(value: conversation[:external_id])}")
              conv_check_response(response: response, resource_path: "chats/#{conversation[:external_id]}")
              join_url = response.body.dig('onlineMeetingInfo', 'joinWebUrl')
              if join_url
                discovered = conv_collect(reader: reader, path: 'me/onlineMeetings',
                                          params: { '$filter' => "JoinWebUrl eq '#{join_url.gsub("'", "''")}'" })
                resources << discovered.except(:items)
                meetings = conv_stored_resources(reader: reader, conversation: conversation, kind: 'meeting')
              end
            end
            [Array(meetings[:resources]), resources]
          end

          def conv_refresh_transcripts(reader:, meetings:)
            meetings.map do |meeting|
              path = "me/onlineMeetings/#{conv_segment(value: meeting[:external_id])}/transcripts"
              transcripts = conv_collect(reader: reader, path: path, params: { '$top' => 50 })
              transcripts[:items].each do |transcript|
                content_path = "#{path}/#{conv_segment(value: transcript['id'])}/content"
                response = reader[:connection].get(content_path) { |request| request.headers['Accept'] = 'text/vtt' }
                conv_check_response(response: response, resource_path: content_path)
                conv_record_sync(reader: reader, path: content_path, complete: true)
              end
              transcripts.except(:items)
            end
          end

          def conv_transcript_artifact(reader:, resource:, limit:)
            segments = Legion::Extensions::MicrosoftTeams::Runners::Storage.read_transcript_segments(
              reader_key: reader[:reader_key], artifact_id: resource[:id], representation_key: resource[:representation_key]
            )
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable) if segments[:error] || segments[:success] == false

            utterances = Array(segments[:segments])
            resource.except(:body).merge(utterances: utterances.last(limit), utterances_truncated: utterances.size > limit,
                                         format_supported: segments[:format_supported] == true)
          end

          def conv_recent_result(person:, scope:, snapshots:, limit:, directory_coverage:)
            meeting_context = snapshots.filter_map { |snapshot| snapshot[:meeting_context] }
            coverage = conv_recent_coverage(snapshots: snapshots, meeting_context: meeting_context, directory_coverage: directory_coverage)
            denied = (coverage[:conversations] + coverage[:spoken]).flat_map { |entry| Array(entry[:resources]) }
                                                                   .find { |resource| DENIAL_ERRORS.include?(resource[:error]) }
            if denied
              return { success: false, status: denied[:error], error: denied[:error], person: person, candidates: person[:conversations], coverage: coverage }
            end

            coverage[:chat_complete] = snapshots.all? { |snapshot| snapshot[:coverage][:latest_complete] }
            complete = coverage[:chat_complete] && meeting_context.all? { |context| context[:coverage][:complete] }
            selected = snapshots.reject { |snapshot| snapshot[:messages].empty? }
                                .max_by { |snapshot| snapshot[:messages].map { |message| conv_message_time(message: message) }.max }
            unless selected
              status = complete ? :not_found : :incomplete
              return { success: false, status: status, error: status, person: person, scope: scope, messages: [],
                       meeting_context: meeting_context, coverage: coverage, selection_basis: :latest_chat_message }
            end

            ordered = conv_ordered_thread(snapshot: selected)
            messages = ordered.last(limit)
            context = conv_exchange_context(ordered: ordered, messages: messages)
            all_messages = (context + messages).sort_by { |message| conv_message_time(message: message) }
            coverage.merge!(conv_exchange_coverage(messages: all_messages, history_complete: selected[:coverage][:complete] == true))
            complete &&= %i[two_sided one_sided].include?(coverage[:exchange_status])
            coverage[:complete] = complete
            { success: complete, status: complete ? :ok : :incomplete, person: person, scope: scope,
              conversation: selected[:conversation], messages: messages, context: context, coverage: coverage,
              meeting_context: meeting_context, selection_basis: :latest_chat_message,
              sources: all_messages.map { |message| message.slice(:source_id, :external_id, :source_link, :source_kind, :conversation_id) }.uniq }
          end

          def conv_recent_coverage(snapshots:, meeting_context:, directory_coverage:)
            coverage = { directory:     directory_coverage,
                         conversations: snapshots.map { |snapshot| { conversation_id: snapshot[:conversation][:id], **snapshot[:coverage] } } }
            coverage[:source_types] = [:chat_message]
            coverage[:source_types] << :meeting_transcript unless meeting_context.empty?
            coverage[:spoken] = meeting_context.map { |context| { conversation_id: context[:conversation_id], **context[:coverage] } }
            coverage
          end

          def conv_ordered_thread(snapshot:)
            ordered = snapshot[:messages].sort_by { |message| [conv_message_time(message: message), message[:source_id].to_s] }
            return ordered unless snapshot[:conversation][:kind] == 'channel'

            latest = ordered.last
            root = latest[:reply_to_id] || latest[:external_id] || latest[:source_id]
            ordered.select do |message|
              [message[:external_id], message[:source_id], message[:reply_to_id]].compact.map(&:to_s).include?(root.to_s)
            end
          end

          def conv_exchange_context(ordered:, messages:)
            context = ordered.select do |message|
              messages.any? { |recent| recent[:reply_to_id] && [message[:external_id], message[:source_id]].compact.include?(recent[:reply_to_id]) }
            end - messages
            speakers = messages.filter_map { |message| message[:sender_identity_id] }.uniq
            if speakers.size == 1
              previous_speaker = (ordered - messages).reverse.find { |message| message[:sender_identity_id] && message[:sender_identity_id] != speakers.first }
              context << previous_speaker if previous_speaker && !context.include?(previous_speaker)
            end
            context
          end

          def conv_exchange_coverage(messages:, history_complete:)
            both_speakers = messages.filter_map { |message| message[:sender_identity_id] }.uniq.size > 1
            status = if both_speakers
                       :two_sided
                     elsif messages.any? { |message| message[:sender_identity_id].nil? }
                       :unresolved_speakers
                     elsif history_complete
                       :one_sided
                     else
                       :incomplete
                     end
            { both_speakers: both_speakers, history_complete: history_complete, exchange_status: status }
          end

          def conv_collect(reader:, path:, params: {})
            items = []
            pages = 0
            next_link = path
            maximum = conv_setting(name: :max_pages, default: 100)
            while next_link && pages < maximum
              response = pages.zero? ? reader[:connection].get(next_link, params) : reader[:connection].get(next_link)
              conv_check_response(response: response, resource_path: path)
              body = response.body
              unless body.is_a?(Hash) && body['value'].is_a?(Array)
                raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :invalid_graph_response, resource_path: path)
              end

              items.concat(body['value'])
              pages += 1
              next_link = body['@odata.nextLink']
              next unless next_link

              uri = URI.parse(next_link)
              unless uri.scheme == 'https' && uri.host == 'graph.microsoft.com' && uri.userinfo.nil?
                raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :invalid_graph_next_link, resource_path: path)
              end
            end
            conv_record_sync(reader: reader, path: path, complete: next_link.nil?, next_link: next_link)
            { items: items, complete: next_link.nil?, pages: pages, next_link: next_link, resource_path: path }
          rescue Legion::Extensions::MicrosoftTeams::Errors::QueryFailure => e
            log.warn "Teams conversation source read failed: #{e.code}"
            if DENIAL_ERRORS.include?(e.code)
              Legion::Extensions::MicrosoftTeams::Runners::Storage.invalidate_reader(reader_key: reader[:reader_key], resource_path: path)
              items.clear
            end
            conv_record_sync(reader: reader, path: path, complete: false, next_link: next_link, error: e.code)
            { items: items, complete: false, pages: pages, next_link: next_link, resource_path: path, error: e.code }
          end

          def conv_record_sync(reader:, path:, complete:, next_link: nil, error: nil, resource_paths: nil)
            result = Legion::Extensions::MicrosoftTeams::Runners::Storage.record_sync(
              reader_key: reader[:reader_key], resource_path: path, complete: complete, next_link: next_link, error: error,
              resource_paths: resource_paths
            )
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :store_unavailable, resource_path: path) unless result[:success]
          end

          def conv_check_response(response:, resource_path:)
            code = case response.status
                   when 200..299 then nil
                   when 401 then :authentication_required
                   when 403 then :access_denied
                   else :graph_error
                   end
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: code, resource_path: resource_path) if code
            return unless response.body.is_a?(Hash) && response.body['error']

            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :graph_error, resource_path: resource_path)
          end

          def conv_setting(name:, default:)
            value = (settings[:store] || {})[name]
            value.is_a?(Integer) && value.positive? ? value : default
          end

          def conv_segment(value:)
            raise Legion::Extensions::MicrosoftTeams::Errors::QueryFailure.new(code: :unresolved_conversation) if value.to_s.empty?

            URI.encode_www_form_component(value.to_s).gsub('+', '%20')
          end

          def conv_message_time(message:)
            value = message[:created_at]
            return value.to_time.to_f if value.respond_to?(:to_time)
            return -Float::INFINITY if value.nil?

            Time.iso8601(value.to_s).to_f
          end

          def conv_failure_result(error:)
            code = error.is_a?(Legion::Extensions::MicrosoftTeams::Errors::QueryFailure) ? error.code : :source_unavailable
            code = :store_unavailable if error.class.name.end_with?('PersistenceFailed')
            log.warn "Teams conversation query failed: #{code} (#{error.class})"
            { success: false, status: code, error: code,
              action: 'Check delegated authentication, Teams permissions, and source-store availability, then retry.' }
          end
        end
      end
    end
  end
end
