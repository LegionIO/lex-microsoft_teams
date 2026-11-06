# frozen_string_literal: true

require 'faraday'
require 'legion/extensions/microsoft_teams/faraday/throttle_circuit'
require 'legion/extensions/microsoft_teams/faraday/retry_after'
require 'legion/extensions/microsoft_teams/faraday/read_store'

module Legion
  module Extensions
    module MicrosoftTeams
      module Helpers
        module Client
          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          def graph_connection(token: nil, api_url: 'https://graph.microsoft.com/v1.0', refresh: false, **)
            token ||= entra_delegated_token
            ::Faraday.new(url: api_url) do |conn|
              conn.request :json
              conn.use Legion::Extensions::MicrosoftTeams::Faraday::ReadStore, **read_store_options(refresh: refresh, source: :graph)
              conn.use Legion::Extensions::MicrosoftTeams::Faraday::ThrottleCircuit, **throttle_circuit_options
              conn.use Legion::Extensions::MicrosoftTeams::Faraday::RetryAfter, **retry_after_options
              conn.response :json, content_type: /\bjson$/
              conn.headers['Authorization'] = "Bearer #{token}" if token
              conn.headers['Content-Type'] = 'application/json'
            end
          end

          def bot_connection(token: nil, service_url: 'https://smba.trafficmanager.net/teams/', refresh: false, **)
            ::Faraday.new(url: service_url) do |conn|
              conn.request :json
              conn.use Legion::Extensions::MicrosoftTeams::Faraday::ReadStore, **read_store_options(refresh: refresh, source: :bot)
              conn.use Legion::Extensions::MicrosoftTeams::Faraday::ThrottleCircuit, **throttle_circuit_options
              conn.use Legion::Extensions::MicrosoftTeams::Faraday::RetryAfter, **retry_after_options
              conn.response :json, content_type: /\bjson$/
              conn.headers['Authorization'] = "Bearer #{token}" if token
              conn.headers['Content-Type'] = 'application/json'
            end
          end

          def user_path(user_id = 'me')
            user_id == 'me' ? 'me' : "users/#{URI.encode_uri_component(user_id.to_s)}"
          end

          def oauth_connection(tenant_id: 'common', **)
            ::Faraday.new(url: "https://login.microsoftonline.com/#{tenant_id}") do |conn|
              conn.request :url_encoded
              conn.response :json, content_type: /\bjson$/
            end
          end

          private

          def read_store_options(refresh:, source:)
            configured = respond_to?(:settings, true) ? settings : {}
            store = configured[:store] || configured['store'] || {}
            {
              configuration: Legion::Extensions::MicrosoftTeams.default_settings.fetch(:store).merge(store.transform_keys(&:to_sym)),
              refresh:       refresh,
              source:        source
            }
          end

          def entra_delegated_token
            Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'Client#entra_delegated_token')
            nil
          end

          def throttle_circuit_options
            cfg = throttle_circuit_settings || {}
            {
              soft_percentage: fetch_setting(cfg, :soft_percentage, 0.8),
              soft_ttl:        fetch_setting(cfg, :soft_ttl,        60),
              fallback_ttl:    fetch_setting(cfg, :fallback_ttl,    60),
              insights_ttl:    fetch_setting(cfg, :insights_ttl,    600),
              logger:          retry_after_logger
            }
          end

          def throttle_circuit_settings
            return nil unless respond_to?(:settings, true)

            section = settings
            return nil unless section.respond_to?(:dig)

            section.dig(:client, :throttle_circuit) || section.dig('client', 'throttle_circuit')
          end

          # Tunable knobs for the Retry-After middleware. Reads from the lex
          # settings under `client.retry.*` (rooted at the gem's settings
          # namespace via `Helpers::Lex`, so the full key is
          # `microsoft_teams.client.retry.*`). Uses `fetch` rather than `||`
          # so an operator who explicitly sets `max_retries: 0` to disable
          # retries gets exactly that — not the default. Wires the Lex
          # logger so retry / giveup events get structured logging.
          def retry_after_options
            cfg = retry_after_settings || {}
            {
              max_retries:    fetch_setting(cfg, :max_retries,    3),
              max_wait:       fetch_setting(cfg, :max_wait,       60.0),
              jitter:         fetch_setting(cfg, :jitter,         0.2),
              fallback_wait:  fetch_setting(cfg, :fallback_wait,  1.0),
              retry_statuses: fetch_setting(cfg, :retry_statuses,
                                            Legion::Extensions::MicrosoftTeams::Faraday::RetryAfter::DEFAULT_RETRY_STATUSES),
              logger:         retry_after_logger
            }
          end

          def retry_after_settings
            return nil unless respond_to?(:settings, true)

            section = settings
            return nil unless section.respond_to?(:dig)

            section.dig(:client, :retry) || section.dig('client', 'retry')
          end

          # Read a setting under both symbol and string keys, falling back
          # to `default` only when neither is present. `fetch` is required
          # so falsey values (0, false, nil) survive — `||` would silently
          # promote them to the default.
          def fetch_setting(cfg, key, default)
            cfg.fetch(key) { cfg.fetch(key.to_s, default) }
          end

          # Bind the Lex logger so the middleware emits structured retry /
          # giveup events. If `log` raises before the include chain is
          # ready, fall back to `Legion::Logging` (the underlying logger
          # the helper wraps) so we never silently lose telemetry — losing
          # those signals is exactly how the original fleet outage went
          # undiagnosed for days.
          def retry_after_logger
            log
          rescue StandardError => e
            fallback = defined?(::Legion::Logging) ? ::Legion::Logging : nil
            fallback&.error("[microsoft_teams][client] retry_after_logger fallback: #{e.class}: #{e.message}")
            fallback
          end
        end
      end
    end
  end
end
