# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Actor
        class MeetingIngest < Legion::Extensions::Actors::Every
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::MicrosoftTeams::Helpers::ThrottleAware

          def runner_class    = self.class
          def runner_function = 'manual'
          def run_now?        = false
          def use_runner?     = false
          def check_subtask?  = false
          def generate_task?  = false

          def time
            settings.dig(:meeting_ingest, :interval)
          end

          def enabled?
            settings.dig(:meeting_ingest, :enabled) &&
              Legion::Extensions::Identity::Entra::Helpers::TokenManager.respond_to?(:load_token)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'MeetingIngest#enabled?')
            false
          end

          def manual
            with_throttle_deferral do
              token = Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
              next { success: false, error: 'token_unavailable' } if token.to_s.empty?

              runner = Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::MeetingArtifacts)
              result = runner.ingest_meetings(token: token)
              defer_for(result[:retry_after] || Legion::Extensions::MicrosoftTeams::Helpers::ThrottleAware::DEFAULT_DEFERRAL) if result[:throttled]
              result
            end
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'MeetingIngest#manual')
            { success: false, error: e.message }
          end
        end
      end
    end
  end
end
