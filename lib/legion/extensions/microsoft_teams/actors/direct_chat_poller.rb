# frozen_string_literal: true

require 'digest'

module Legion
  module Extensions
    module MicrosoftTeams
      module Actor
        class DirectChatPoller < Legion::Extensions::Actors::Every
          include Legion::Extensions::MicrosoftTeams::Helpers::Client
          include Legion::Extensions::MicrosoftTeams::Helpers::HighWaterMark

          def initialize(**opts)
            return unless enabled?

            @bot_id = bot_id_from_settings
            super
          end

          def runner_class    = Legion::Extensions::MicrosoftTeams::Runners::Bot
          def runner_function = 'handle_message'
          def time            = settings.dig(:direct_chat_poller, :interval)
          def delay           = 60
          def run_now?        = false
          def use_runner?     = false
          def check_subtask?  = false
          def generate_task?  = false

          def enabled?
            settings.dig(:direct_chat_poller, :enabled) &&
              defined?(Legion::Extensions::MicrosoftTeams::Runners::Bot) &&
              Legion.const_defined?(:Transport, false)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'DirectChatPoller#enabled?')
            false
          end

          def manual
            log.debug('DirectChatPoller#manual starting')
            token = delegated_token
            unless token
              log.debug('No token available, skipping poll')
              return
            end

            log.info('Polling bot DM chats')
            chats = fetch_bot_chats(token: token)
            log.info("DirectChatPoller found #{chats.length} bot chats")
            chats.each { |chat| poll_chat(chat_id: chat['id'], token: token) }
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'DirectChatPoller#manual')
          end

          private

          def fetch_bot_chats(token:)
            log.debug('DirectChatPoller#fetch_bot_chats')
            conn = graph_connection(token: token, refresh: true)
            return [] if @bot_id.to_s.empty?

            response = conn.get('me/chats', { '$filter' => "chatType eq 'oneOnOne'", '$top' => 50, '$expand' => 'members' })
            (response.body&.dig('value') || []).select do |chat|
              Array(chat['members']).any? { |member| member['userId'] == @bot_id }
            end
          end

          def poll_chat(chat_id:, token:)
            log.debug("DirectChatPoller#poll_chat chat_id=#{chat_id}")
            conn = graph_connection(token: token, refresh: true)
            response = conn.get("chats/#{URI.encode_uri_component(chat_id.to_s)}/messages",
                                { '$top' => 10, '$orderby' => 'createdDateTime desc' })
            messages = response.body&.dig('value') || []
            return unless response.headers['x-legion-source-persisted'] == 'true'

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return if reader[:reader_key].to_s.empty?

            hwm_scope = "#{reader[:reader_key]}:direct:#{chat_id}"
            normalized = normalize_messages(messages)
            unless get_hwm(chat_id: hwm_scope)
              set_hwm(chat_id: hwm_scope, timestamp: Time.now.utc.iso8601(7))
              return
            end

            new_msgs = new_messages(chat_id: hwm_scope, messages: normalized)
            new_msgs.reject! { |m| m[:from_id] == @bot_id }
            return if new_msgs.empty?

            log.info("DirectChatPoller chat #{chat_id}: #{new_msgs.length} new message(s)")
            new_msgs.each do |msg|
              publish_message(msg.merge(chat_id: chat_id, conversation_id: chat_id, owner_id: msg[:from_id],
                                        mode: :direct, live: true, source_persisted: true, source_namespace: 'graph',
                                        reader_key: reader[:reader_key], tenant_id: reader[:tenant_id],
                                        source_path: "/chats/#{URI.encode_uri_component(chat_id.to_s)}/messages/#{URI.encode_uri_component(msg[:id].to_s)}"))
            end
            update_hwm_from_messages(chat_id: hwm_scope, messages: new_msgs)
          end

          def publish_message(payload)
            Legion::Extensions::MicrosoftTeams::Transport::Messages::TeamsMessage.new.publish(payload)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'DirectChatPoller#publish_message')
            raise
          end

          def normalize_messages(messages)
            messages.filter_map do |m|
              next unless m['id'] && m['createdDateTime']
              next if m['deletedDateTime'] || m['messageType'] != 'message'

              {
                id:              m['id'],
                raw_source:      m,
                from:            { id: m.dig('from', 'user', 'id'), name: m.dig('from', 'user', 'displayName') },
                createdDateTime: m['createdDateTime'],
                text:            m.dig('body', 'content') || '',
                from_id:         m.dig('from', 'user', 'id'),
                from_name:       m.dig('from', 'user', 'displayName'),
                content_type:    m.dig('body', 'contentType') || 'text'
              }
            end
          end

          def bot_id_from_settings
            settings.dig(:bot, :bot_id)
          end

          def delegated_token
            Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'DirectChatPoller#delegated_token')
            nil
          end
        end
      end
    end
  end
end
