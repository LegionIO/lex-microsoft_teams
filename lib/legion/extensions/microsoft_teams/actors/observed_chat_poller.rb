# frozen_string_literal: true

require 'digest'

module Legion
  module Extensions
    module MicrosoftTeams
      module Actor
        class ObservedChatPoller < Legion::Extensions::Actors::Every
          include Legion::Extensions::MicrosoftTeams::Helpers::Client
          include Legion::Extensions::MicrosoftTeams::Helpers::HighWaterMark

          def initialize(**opts)
            return unless enabled?

            super
          end

          def runner_class    = Legion::Extensions::MicrosoftTeams::Runners::Bot
          def runner_function = 'observe_message'
          def time            = settings.dig(:observed_chat_poller, :interval)
          def delay           = 180
          def run_now?        = false
          def use_runner?     = false
          def check_subtask?  = false
          def generate_task?  = false

          def enabled?
            settings.dig(:observed_chat_poller, :enabled) &&
              settings.dig(:bot, :observe, :enabled) &&
              defined?(Legion::Extensions::MicrosoftTeams::Runners::Bot) &&
              Legion.const_defined?(:Transport, false)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ObservedChatPoller#enabled?')
            false
          end

          def subscription_registry
            @subscription_registry ||= Legion::Extensions::MicrosoftTeams::Helpers::SubscriptionRegistry.new
          end

          def manual
            log.debug('ObservedChatPoller#manual starting')
            token = delegated_token
            return unless token

            subscriptions = subscription_registry.active_subscriptions
            log.debug("ObservedChatPoller#manual subscriptions=#{subscriptions.length}")
            subscriptions.each do |sub|
              poll_observed_chat(
                chat_id: sub[:chat_id], owner_id: sub[:owner_id],
                peer_name: sub[:peer_name], token: token
              )
            end
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ObservedChatPoller#manual')
          end

          private

          def poll_observed_chat(chat_id:, owner_id:, peer_name:, token:)
            log.debug("ObservedChatPoller#poll_observed_chat chat_id=#{chat_id} peer_name=#{peer_name}")
            conn = graph_connection(token: token, refresh: true)
            response = conn.get("chats/#{URI.encode_uri_component(chat_id.to_s)}/messages",
                                { '$top' => 10, '$orderby' => 'createdDateTime desc' })
            messages = response.body&.dig('value') || []
            return unless response.headers['x-legion-source-persisted'] == 'true'

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return if reader[:reader_key].to_s.empty?

            hwm_scope = "#{reader[:reader_key]}:observe:#{chat_id}"
            unless get_hwm(chat_id: hwm_scope)
              set_hwm(chat_id: hwm_scope, timestamp: Time.now.utc.iso8601(7))
              return
            end

            new_msgs = new_messages(chat_id: hwm_scope, messages: normalize_messages(messages))
            return if new_msgs.empty?

            new_msgs.each do |msg|
              publish_message(msg.merge(
                                chat_id:   chat_id,
                                mode:      :observe,
                                owner_id:  owner_id,
                                peer_name: peer_name,
                                live: true, source_persisted: true, source_namespace: 'graph',
                                reader_key: reader[:reader_key], tenant_id: reader[:tenant_id],
                                source_path: "/chats/#{URI.encode_uri_component(chat_id.to_s)}/messages/#{URI.encode_uri_component(msg[:id].to_s)}"
                              ))
            end
            update_hwm_from_messages(chat_id: hwm_scope, messages: new_msgs)
          end

          def publish_message(payload)
            Legion::Extensions::MicrosoftTeams::Transport::Messages::TeamsMessage.new.publish(payload)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ObservedChatPoller#publish_message')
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

          def delegated_token
            Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ObservedChatPoller#delegated_token')
            nil
          end
        end
      end
    end
  end
end
