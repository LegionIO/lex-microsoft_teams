# frozen_string_literal: true

require 'base64'
require 'concurrent/map'
require 'digest'
require 'time'
require 'faraday'
require 'legion/json'
require 'legion/logging'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/extensions/microsoft_teams/errors'
require 'legion/extensions/microsoft_teams/runners/storage'

module Legion
  module Extensions
    module MicrosoftTeams
      module Faraday
        class ReadStore < ::Faraday::Middleware
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          PERSISTED_HEADER = 'x-legion-source-persisted'
          RESPONSE_HEADERS = %w[content-type content-location etag last-modified location].freeze
          DENIED_TOKENS = Concurrent::Map.new

          def initialize(app, configuration:, refresh: false, source: :graph)
            super(app)
            @configuration = configuration
            @refresh = refresh
            @source = source
          end

          def call(env)
            return @app.call(env) unless @configuration[:enabled]

            token = env.request_headers['Authorization'].to_s[/\ABearer\s+(.+)\z/i, 1]
            return @app.call(env) if token.to_s.empty?

            token_hash = Digest::SHA256.hexdigest(token)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: token_hash)
            representation = json_dump({ accept: env.request_headers['Accept'], prefer: env.request_headers['Prefer'] })
            cached = cached_response(env: env, reader: reader, representation: representation) unless DENIED_TOKENS.key?(token_hash)
            return cached if cached

            request = { url: env.url.to_s, method: env.method, body: env.body, representation: representation }
            @app.call(env).on_complete do |response|
              capture_response(response: response, request: request, token: token, token_hash: token_hash, reader: reader)
            end
          end

          private

          def cached_response(env:, reader:, representation:)
            return if @refresh || env.method != :get || !reader[:reader_key]

            cached = Legion::Extensions::MicrosoftTeams::Runners::Storage.read_response(
              request_url: env.url.to_s, reader_key: reader[:reader_key], representation_key: representation
            )
            return unless cached[:hit]

            env.status = cached.fetch(:status)
            env.body = cached[:body]
            env.response_headers = ::Faraday::Utils::Headers.new(cached[:headers] || {})
            env.response_headers[PERSISTED_HEADER] = 'true'
            ::Faraday::Response.new(env)
          end

          def capture_response(response:, request:, token:, token_hash:, reader:)
            response.response_headers[PERSISTED_HEADER] = 'false'
            if [401, 403].include?(response.status)
              DENIED_TOKENS[token_hash] = { reader_key: reader[:reader_key] || DENIED_TOKENS[token_hash]&.dig(:reader_key) }
              Legion::Extensions::MicrosoftTeams::Runners::Storage.invalidate_reader(reader_key: reader[:reader_key]) if reader[:reader_key]
              return
            end
            return unless (200..299).cover?(response.status)

            context = verified_context(token: token, token_hash: token_hash, url: response.url)
            if (denial = DENIED_TOKENS[token_hash])
              invalidated = Legion::Extensions::MicrosoftTeams::Runners::Storage.invalidate_reader(
                reader_key: denial[:reader_key] || context[:reader_key]
              )
              unless invalidated[:success]
                persistence_failed(method: request[:method])
                return
              end
            end
            verified = Legion::Extensions::MicrosoftTeams::Runners::Storage.record_reader(token_hash: token_hash, **context)
            result = Legion::Extensions::MicrosoftTeams::Runners::Storage.record_response(
              request_url:        request[:url],
              method:             request[:method],
              request_body:       request[:body],
              reader_key:         context[:reader_key],
              tenant_id:          context[:tenant_id],
              body:               response.body,
              status:             response.status,
              headers:            response.response_headers.select { |key, _| RESPONSE_HEADERS.include?(key.downcase) },
              source:             @source,
              representation_key: request[:representation]
            )
            if verified[:success] && result[:success]
              DENIED_TOKENS.delete(token_hash)
              response.response_headers[PERSISTED_HEADER] = 'true'
              return
            end

            persistence_failed(method: request[:method])
          rescue StandardError => e
            raise if e.is_a?(Legion::Extensions::MicrosoftTeams::Errors::PersistenceFailed)

            log.error("Teams source persistence failed (#{e.class}): #{e.message}")
            persistence_failed(method: request[:method])
          end

          def persistence_failed(method:)
            if method == :get
              raise Legion::Extensions::MicrosoftTeams::Errors::PersistenceFailed,
                    'Teams read succeeded upstream but could not be persisted; ingestion was not acknowledged'
            end

            log.error('Teams mutation succeeded upstream but persistence failed; do not repeat the mutation to repair the local store')
          end

          # Claims establish a reusable reader scope only after the upstream accepted
          # this exact credential. An unverified JWT never unlocks persisted data.
          def verified_context(token:, token_hash:, url:)
            claims = accepted_claims(token: token)
            expires_at = Time.now.utc + @configuration.fetch(:authorization_ttl)
            expires_at = [expires_at, Time.at(claims[:exp]).utc].min if claims[:exp].is_a?(Numeric)
            subject = claims[:oid] || claims[:sub]
            reader_key = token_hash
            if claims[:tid] && subject
              scope = [@source, url.host, claims[:aud], claims[:tid], subject,
                       claims[:appid] || claims[:azp], claims[:idtyp],
                       claims[:scp].to_s.split.sort, Array(claims[:roles]).sort, Array(claims[:groups]).sort]
              reader_key = Digest::SHA256.hexdigest(json_dump(scope))
            end
            {
              reader_key:   reader_key,
              tenant_id:    claims[:tid],
              expires_at:   expires_at,
              subject_id:   claims[:oid],
              subject_kind: claims[:scp].to_s.empty? ? 'application' : 'user'
            }
          end

          def accepted_claims(token:)
            parts = token.split('.')
            return {} unless parts.length == 3

            claims = json_load(Base64.urlsafe_decode64(parts[1]))
            claims.is_a?(Hash) ? claims : {}
          rescue StandardError => e
            log.debug("Teams accepted an opaque credential; retaining token-scoped storage (#{e.class})")
            {}
          end
        end
      end
    end
  end
end
