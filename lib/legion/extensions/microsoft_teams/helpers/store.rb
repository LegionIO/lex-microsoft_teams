# frozen_string_literal: true

require 'base64'
require 'cgi'
require 'digest'
require 'time'
require 'uri'
require 'legion/cache/helper'
require 'legion/data/helper'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module MicrosoftTeams
      module Helpers
        module Store
          include Legion::Cache::Helper
          include Legion::Data::Helper
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          MODEL_NAMES = {
            readers: :ReaderContext, responses: :SourceResponse, conversations: :SourceConversation,
            participants: :SourceParticipant, messages: :SourceMessage, artifacts: :SourceArtifact,
            cues: :TranscriptCue, observations: :SourceObservation, coverage: :SyncCoverage
          }.freeze

          private

          def store_settings
            defaults = Legion::Extensions::MicrosoftTeams.default_settings.fetch(:store)
            defaults.merge(settings.fetch(:store, {}))
          end

          def store_database
            raise IOError, 'Teams source storage is disabled' unless store_settings[:enabled]
            raise IOError, 'Legion::Data is unavailable' unless defined?(Legion::Data::Connection) &&
                                                                Legion::Data.respond_to?(:connected?) && Legion::Data.connected?

            data_connection
          end

          def store_model(kind:)
            Legion::Extensions::MicrosoftTeams::Data::Model.const_get(MODEL_NAMES.fetch(kind), false)
          end

          def store_digest(parts:)
            Digest::SHA256.hexdigest(json_dump(parts))
          end

          def store_reader_scope(reader_key:)
            raise ArgumentError, 'reader_key is required' if reader_key.to_s.empty?

            store_digest(parts: [reader_key])
          end

          def store_namespace(source:, tenant_id:, reader_key:)
            # Neither a missing tenant nor a local/Bot account proves Graph identity.
            source.to_s == 'graph' && !tenant_id.to_s.empty? ? "graph:#{tenant_id}" : "#{source}:#{reader_key}"
          end

          def store_resource_path(request_url:)
            path = URI.parse(request_url.to_s).path.to_s
            path = "/#{path}" unless path.start_with?('/')
            path = path.sub(%r{\A/(?:v1\.0|beta)(?=/|\z)}, '').delete_suffix('/')
            path.split('/').map { |part| store_path_segment(value: URI::DEFAULT_PARSER.unescape(part)) }.join('/')
          end

          def store_request_identity(request_url:)
            uri = URI.parse(request_url.to_s)
            [uri.scheme, uri.host&.downcase, uri.port, uri.userinfo, uri.path, URI.decode_www_form(uri.query.to_s).sort]
          end

          def store_path_segment(value:)
            URI.encode_www_form_component(value.to_s).gsub('+', '%20')
          end

          def store_message_path(conversation:, message:)
            path = "#{conversation[:resource_path]}/messages"
            path += "/#{store_path_segment(value: message[:reply_to_id])}/replies" if conversation[:kind] == 'channel' && message[:reply_to_id]
            "#{path}/#{store_path_segment(value: message[:external_id])}"
          end

          def store_route(request_url:)
            path = store_resource_path(request_url: request_url)
            parts = path.split('/').reject(&:empty?).map { |part| URI::DEFAULT_PARSER.unescape(part) }
            channel_index = parts.index('channels') || parts.index('allChannels') || parts.index('incomingChannels')
            chat_index = parts.index('chats')
            conversation_path = if channel_index && parts[channel_index + 1]
                                  team = store_path_segment(value: parts[parts.index('teams').to_i + 1])
                                  "/teams/#{team}/channels/#{store_path_segment(value: parts[channel_index + 1])}"
                                elsif chat_index && parts[chat_index + 1]
                                  "/chats/#{store_path_segment(value: parts[chat_index + 1])}"
                                end
            message_index = parts.index('messages')
            reply_index = parts.index('replies')
            {
              path: path, parts: parts, conversation_path: conversation_path,
              conversation_external_id: channel_index ? parts[channel_index + 1] : (chat_index && parts[chat_index + 1]),
              team_id: channel_index && parts.index('teams') ? parts[parts.index('teams') + 1] : nil,
              kind: channel_index ? 'channel' : nil,
              message_id: reply_index ? parts[reply_index + 1] : (message_index && parts[message_index + 1]),
              reply_to_id: reply_index && message_index ? parts[message_index + 1] : nil
            }
          end

          def store_time(value:)
            return value.to_time.getlocal if value.respond_to?(:to_time)
            return nil if value.nil? || value.to_s.empty?
            return Time.at(value > 10_000_000_000 ? value / 1000.0 : value) if value.is_a?(Numeric)

            Time.parse(value.to_s).getlocal
          rescue ArgumentError => e
            log.warn("Teams source timestamp rejected: #{e.class}")
            nil
          end

          def store_string_keys(value:)
            case value
            when Hash then value.to_h { |key, item| [key.to_s, store_string_keys(value: item)] }
            when Array then value.map { |item| store_string_keys(value: item) }
            else value
            end
          end

          def store_encode(body:)
            if body.is_a?(String)
              { body_data: Base64.strict_encode64(body.b), body_encoding: "base64:#{body.encoding.name}" }
            else
              { body_data: json_dump(body), body_encoding: 'json' }
            end
          end

          def store_decode(row:)
            return store_string_keys(value: json_load(row[:body_data])) if row[:body_encoding] == 'json'

            Base64.strict_decode64(row[:body_data]).force_encoding(row[:body_encoding].split(':', 2).last)
          end

          def store_plain_text(body:)
            content = body.is_a?(Hash) ? body['content'].to_s : body.to_s
            CGI.unescapeHTML(content.gsub(%r{<br\s*/?\s*>|</p>|</div>}i, "\n").gsub(/<[^>]*>/m, '')).strip
          end

          def store_cache_lookup(key:)
            return nil unless Legion::Cache.respond_to?(:connected?) && cache_connected?

            cache_get(key)
          rescue StandardError => e
            log.warn("Teams source cache lookup failed: #{e.class}")
            nil
          end

          def store_cache_remember(key:, id:)
            return unless Legion::Cache.respond_to?(:connected?) && cache_connected?

            cache_set(key, id, ttl: store_settings[:cache_ttl], phi: true)
          rescue StandardError => e
            log.warn("Teams source cache write failed: #{e.class}")
          end

          def store_cache_forget(key:)
            return unless Legion::Cache.respond_to?(:connected?) && cache_connected?

            cache_delete(key)
          rescue StandardError => e
            log.warn("Teams source cache invalidation failed: #{e.class}")
          end

          def store_lookup(kind:, key:, value:)
            cache_key = "teams:store:#{kind}:#{value}"
            cached_id = store_cache_lookup(key: cache_key)
            model = store_model(kind: kind)
            row = model[cached_id] if cached_id.is_a?(Integer)
            row = nil if row && row.values[key] != value
            row ||= model[key => value]
            store_cache_remember(key: cache_key, id: row.id) if row && !cached_id
            row&.values
          end

          def store_coverage(reader_scope:, resource_path:)
            row = store_model(kind: :coverage)[coverage_key: store_digest(parts: [reader_scope, resource_path])]&.values
            return { complete: false, stale: true, last_synced_at: nil, next_link: nil, error: nil } unless row

            { complete: row[:complete], stale: !row[:expires_at] || store_time(value: row[:expires_at]) <= Time.now,
              last_synced_at: row[:last_synced_at], next_link: row[:next_link], error: row[:error], expires_at: row[:expires_at] }
          end

          def store_response_evidence(reader_scope:, resource_path:)
            snapshots = store_model(kind: :responses).where(reader_scope: reader_scope, resource_path: resource_path).naked.all
            continuations = snapshots.filter_map do |row|
              body = store_decode(row: row)
              store_request_identity(request_url: body['@odata.nextLink']) if body.is_a?(Hash) && body['@odata.nextLink']
            end
            initial_pages = snapshots.reject do |row|
              continuations.include?(store_request_identity(request_url: row[:request_url])) ||
                URI.decode_www_form(URI.parse(row[:request_url]).query.to_s).any? do |key, _|
                  %w[$skiptoken $skip skiptoken skip].include?(key.downcase)
                end
            end
            page = initial_pages.max_by { |row| store_time(value: row[:observed_at]) }
            return { complete: false, expires_at: Time.now } unless page

            visited = []
            expiries = []
            observed = []
            loop do
              return { complete: false, expires_at: Time.now } if visited.include?(page[:request_url])

              visited << page[:request_url]
              expiries << store_time(value: page[:expires_at])
              observed << store_time(value: page[:observed_at])
              body = store_decode(row: page)
              next_link = body.is_a?(Hash) ? body['@odata.nextLink'] : nil
              break unless next_link

              continuation = store_request_identity(request_url: next_link)
              page = snapshots.find { |row| store_request_identity(request_url: row[:request_url]) == continuation }
              return { complete: false, expires_at: expiries.min, last_synced_at: observed.min } unless page
            end
            { complete: expiries.min > Time.now, expires_at: expiries.min, last_synced_at: observed.min }
          end

          def store_observations(reader_scope:, entity_kind:, entity_id: nil)
            dataset = store_model(kind: :observations).where(reader_scope: reader_scope, entity_kind: entity_kind)
            dataset = dataset.where(entity_id: entity_id) if entity_id
            dataset.where { expires_at > Time.now }.naked
          end

          def store_payload(row:)
            json_load(row.fetch(:payload_json))
          end

          def store_failure(operation:, exception:)
            # Source bodies, bearer credentials and query strings never enter logs.
            log.warn("Teams source store #{operation} failed: #{exception.class}")
            { success: false, error: 'source_store_unavailable' }
          end
        end
      end
    end
  end
end
