# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Actor
        class PresencePoller < Legion::Extensions::Actors::Every
          include Legion::Extensions::MicrosoftTeams::Helpers::Client
          include Legion::Extensions::MicrosoftTeams::Helpers::ThrottleAware

          def runner_class    = self.class
          def runner_function = 'manual'
          def run_now?        = false
          def use_runner?     = false
          def check_subtask?  = false
          def generate_task?  = false

          def time
            settings.dig(:presence_poller, :interval)
          end

          def enabled?
            settings.dig(:presence_poller, :enabled) &&
              Legion::Extensions::Identity::Entra::Helpers::TokenManager.respond_to?(:load_token)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'PresencePoller#enabled?')
            false
          end

          def manual
            log.debug('PresencePoller#manual starting')
            # Honour a recent Graph throttle by deferring this run; on a
            # 429 the block raises Errors::Throttled, which the mixin
            # converts into a deferral window so the next tick stands down
            # for retry_after seconds instead of re-firing on the interval.
            with_throttle_deferral { poll_presence }
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'PresencePoller#manual')
          end

          private

          def poll_presence
            token = delegated_token
            unless token
              log.debug('No token available, skipping presence poll')
              return
            end

            conn = graph_connection(token: token, refresh: true)
            response = conn.get("#{user_path}/presence")
            presence = response.body
            return unless presence.is_a?(Hash)

            availability = presence['availability']
            activity = presence['activity']
            current = { availability: availability, activity: activity }

            if current == @last_presence
              log.debug("Presence unchanged: availability=#{availability}, activity=#{activity}")
            else
              log.info("Presence changed: availability=#{availability}, activity=#{activity}")
              @last_presence = current
            end
          end

          def delegated_token
            Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'PresencePoller#delegated_token')
            nil
          end
        end
      end
    end
  end
end
