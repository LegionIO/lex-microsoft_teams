# frozen_string_literal: true

require 'digest'
require 'legion/extensions/microsoft_teams/helpers/client'
require 'legion/extensions/microsoft_teams/helpers/identities'
require 'legion/extensions/microsoft_teams/runners/storage'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module ChannelMessages
          extend Legion::Extensions::Definitions
          include Legion::Extensions::MicrosoftTeams::Helpers::Client
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities
          extend self

          def self.trigger_words
            %w[post posts feed thread reply]
          end

          definition :list_channel_messages,
                     desc:          'List messages posted in a Teams channel with pagination and expand support',
                     mcp_prefix:    'teams.list_channel_messages',
                     mcp_category:  'teams_channel_messages',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { team_id:    { type: 'string' },
                                                    channel_id: { type: 'string' },
                                                    top:        { type:        'integer',
                                                                  description: 'Messages per page (default 20, max 50)' },
                                                    max_pages:  { type:        'integer',
                                                                  description: 'Maximum pages to fetch (default 1)' },
                                                    expand:     { type:        'string',
                                                                  description: 'Expand related entities (e.g. replies)' } },
                                      required:   %w[team_id channel_id] },
                     trigger_words: %w[channel history posts feed]

          def list_channel_messages(team_id:, channel_id:, top: 50, max_pages: 1, expand: nil, **)
            per_page = [top, 50].min
            params = { '$top' => per_page }
            params['$expand'] = expand if expand
            conn = graph_connection(**)
            response = conn.get(channel_message_route(team_id: team_id, channel_id: channel_id), params)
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

          definition :get_channel_message,
                     desc:          'Get a specific message from a Teams channel',
                     mcp_prefix:    'teams.get_channel_message',
                     mcp_category:  'teams_channel_messages',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { team_id:    { type: 'string' },
                                                    channel_id: { type: 'string' },
                                                    message_id: { type: 'string' } },
                                      required:   %w[team_id channel_id message_id] },
                     trigger_words: %w[message fetch]

          def get_channel_message(team_id:, channel_id:, message_id:, **)
            path = channel_message_route(team_id: team_id, channel_id: channel_id, message_id: message_id)
            response = graph_connection(**).get(path)
            { result: response.body }
          end

          definition :send_channel_message,
                     desc:          'Post a message to a Teams channel',
                     mcp_prefix:    'teams.send_channel_message',
                     mcp_category:  'teams_channel_messages',
                     mcp_tier:      :elevated,
                     idempotent:    false,
                     inputs:        { properties: { team_id:    { type: 'string' },
                                                    channel_id: { type: 'string' },
                                                    content:    { type: 'string' } },
                                      required:   %w[team_id channel_id content] },
                     trigger_words: %w[post send write]

          def send_channel_message(team_id:, channel_id:, content:, content_type: 'text', attachments: [], **)
            payload = { body: { contentType: content_type, content: content } }
            payload[:attachments] = attachments unless attachments.empty?
            response = graph_connection(**).post(channel_message_route(team_id: team_id, channel_id: channel_id), payload)
            { result: response.body }
          end

          definition :reply_to_channel_message,
                     desc:          'Reply to a thread in a Teams channel',
                     mcp_prefix:    'teams.reply_to_channel_message',
                     mcp_category:  'teams_channel_messages',
                     mcp_tier:      :elevated,
                     idempotent:    false,
                     inputs:        { properties: { team_id:    { type: 'string' },
                                                    channel_id: { type: 'string' },
                                                    message_id: { type: 'string' },
                                                    content:    { type: 'string' } },
                                      required:   %w[team_id channel_id message_id content] },
                     trigger_words: %w[reply respond]

          def reply_to_channel_message(team_id:, channel_id:, message_id:, content:, content_type: 'text', **)
            payload = { body: { contentType: content_type, content: content } }
            path = channel_message_route(team_id: team_id, channel_id: channel_id, message_id: message_id, replies: true)
            response = graph_connection(**).post(path, payload)
            { result: response.body }
          end

          definition :list_channel_message_replies,
                     desc:          'List replies in a Teams channel message thread with pagination',
                     mcp_prefix:    'teams.list_channel_message_replies',
                     mcp_category:  'teams_channel_messages',
                     mcp_tier:      :standard,
                     idempotent:    true,
                     inputs:        { properties: { team_id:    { type: 'string' },
                                                    channel_id: { type: 'string' },
                                                    message_id: { type: 'string' },
                                                    top:        { type:        'integer',
                                                                  description: 'Replies per page (default 50, max 50)' },
                                                    max_pages:  { type:        'integer',
                                                                  description: 'Maximum pages to fetch (default 1)' } },
                                      required:   %w[team_id channel_id message_id] },
                     trigger_words: %w[replies thread]

          def list_channel_message_replies(team_id:, channel_id:, message_id:, top: 50, max_pages: 1, **)
            per_page = [top, 50].min
            params = { '$top' => per_page }
            conn = graph_connection(**)
            path = channel_message_route(team_id: team_id, channel_id: channel_id, message_id: message_id, replies: true)
            response = conn.get(path, params)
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

          definition :edit_channel_message,
                     desc:          'Edit an existing message in a Teams channel',
                     mcp_prefix:    'teams.edit_channel_message',
                     mcp_category:  'teams_channel_messages',
                     mcp_tier:      :elevated,
                     idempotent:    false,
                     inputs:        { properties: { team_id:    { type: 'string' },
                                                    channel_id: { type: 'string' },
                                                    message_id: { type: 'string' },
                                                    content:    { type: 'string' } },
                                      required:   %w[team_id channel_id message_id content] },
                     trigger_words: %w[edit update]

          def edit_channel_message(team_id:, channel_id:, message_id:, content:, content_type: 'text', **)
            payload = { body: { contentType: content_type, content: content } }
            path = channel_message_route(team_id: team_id, channel_id: channel_id, message_id: message_id)
            response = graph_connection(**).patch(path, payload)
            { result: response.body }
          end

          definition :project_channel_messages, mcp_exposed: false

          def project_channel_messages(token:, team_id:, channel_id:, messages:, **)
            counts = { messages: messages.length, stored: 0, skipped: 0, failed: 0, unknown: 0, errors: [] }
            unless defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
              return counts.merge(success: false, partial: true, skipped: messages.length, error: :memory_unavailable)
            end

            token_hash = Digest::SHA256.hexdigest(token.to_s)
            messages.each do |message|
              result = channel_project_message(token_hash: token_hash, team_id: team_id, channel_id: channel_id, message: message)
              count = result[:status] == 'completed' ? :stored : result[:status].to_sym
              counts[count] += 1
              counts[:errors] << { message_id: message.is_a?(Hash) ? message['id'] : nil, error: result[:error] } if result[:error]
            end
            partial = counts[:errors].any? || counts[:failed].positive? || counts[:unknown].positive?
            counts.merge(success: !partial, partial: partial)
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          private

          def channel_message_route(team_id:, channel_id:, message_id: nil, replies: false)
            route = "teams/#{URI.encode_uri_component(team_id.to_s)}/channels/#{URI.encode_uri_component(channel_id.to_s)}/messages"
            route += "/#{URI.encode_uri_component(message_id.to_s)}" if message_id
            route += '/replies' if replies
            route
          end

          def channel_message_source(token_hash:, team_id:, channel_id:, message:)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: token_hash)
            return unless reader[:reader_key] && identity_reader_matches_process?(reader: reader)

            path = "/#{channel_message_route(team_id: team_id, channel_id: channel_id, message_id: message['id'])}"
            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader[:reader_key], source_path: path)
            conversation_path = "/#{channel_message_route(team_id: team_id, channel_id: channel_id).delete_suffix('/messages')}"
            return unless source[:success] && source[:source_path] == path && !source[:version].to_s.empty? &&
                          source.dig(:conversation, :source_kind) == 'graph' && source.dig(:conversation, :kind) == 'channel' &&
                          source.dig(:conversation, :resource_path) == conversation_path &&
                          source.dig(:conversation, :external_id) == channel_id &&
                          source.dig(:message, :external_id) == message['id'] && source.dig(:message, :raw) == message &&
                          source.dig(:message, :body) == message.dig('body', 'content')
            return if message.dig('channelIdentity', 'teamId') && message.dig('channelIdentity', 'teamId') != team_id
            return if message.dig('channelIdentity', 'channelId') && message.dig('channelIdentity', 'channelId') != channel_id

            source.merge(reader_key: reader[:reader_key])
          end

          def channel_project_message(token_hash:, team_id:, channel_id:, message:)
            status = 'unknown'
            return { status: 'failed', error: :invalid_message } unless message.is_a?(Hash) && !message['id'].to_s.empty?
            return { status: 'skipped' } if message['deletedDateTime']

            source = channel_message_source(token_hash: token_hash, team_id: team_id, channel_id: channel_id, message: message)
            return { status: 'failed', error: :source_not_authorized } unless source

            reader_key, source_path, version = source.values_at(:reader_key, :source_path, :version)
            source_key = "#{source_path}:#{version}"
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: reader_key, source_key: source_key, projection: 'message_trace'
            )
            return { status: 'failed', error: claim[:error] || :claim_failed } unless claim[:success]

            unless claim[:claimed]
              return { status: 'skipped' } if claim[:status] == 'completed'

              prior_status = claim[:status] == 'failed' ? 'failed' : 'unknown'
              return { status: prior_status, error: :projection_already_claimed }
            end

            outcome = channel_publish_message(source: source, token_hash: token_hash, team_id: team_id, channel_id: channel_id, message: message)
            status = outcome[:status]
            outcome
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ChannelMessages#project_channel_message')
            outcome = { status: 'unknown', error: e.message }
          ensure
            if claim && claim[:success] && claim[:claimed]
              finalization = Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: reader_key, source_key: source_key, projection: 'message_trace', status: status
              )
              outcome[:error] = finalization[:error] || :claim_finalization_failed if outcome && !finalization[:success]
            end
          end

          def channel_publish_message(source:, token_hash:, team_id:, channel_id:, message:)
            reader_key, source_path, version = source.values_at(:reader_key, :source_path, :version)
            # Only persisted content supplies Memory text; caller labels are not source evidence.
            raw = source.fetch(:message).fetch(:raw)
            sender = raw.dig('from', 'user', 'displayName') || 'Unknown'
            content = source.dig(:message, :body).to_s.gsub(/<[^>]+>/, '').strip
            payload = {
              type: :episodic, content_payload: "#{sender} in #{team_id}/##{channel_id}: #{content}"[0, 5000],
              domain_tags: ['teams', 'channel', "team:#{team_id}", "channel:#{channel_id}", "sender:#{sender}",
                            "reader:#{reader_key}", "source_path:#{source_path}", "source_version:#{source_path}=#{version}"],
              origin: :direct_experience, confidence: 0.7
            }
            memory = channel_memory_runner
            current = channel_message_source(token_hash: token_hash, team_id: team_id, channel_id: channel_id, message: message)
            unless current && current[:reader_key] == reader_key && current[:version] == version
              status = 'failed'
              return { status: status, error: :source_changed }
            end

            result = memory.store_trace(**payload)
            rejected = result.is_a?(Hash) && (result[:success] == false || result['success'] == false)
            trace_id = result[:trace_id] || result['trace_id'] if result.is_a?(Hash)
            status = if rejected
                       'failed'
                     elsif trace_id && !trace_id.to_s.strip.empty?
                       'completed'
                     else
                       'unknown'
                     end
            outcome = { status: status }
            outcome[:error] = rejected ? :memory_rejected : :memory_unacknowledged unless status == 'completed'
            outcome
          end

          def channel_memory_runner
            @channel_memory_runner ||= Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end
        end
      end
    end
  end
end
