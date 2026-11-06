# frozen_string_literal: true

require 'legion/extensions/microsoft_teams/local_cache/extractor'
require 'legion/extensions/microsoft_teams/helpers/identities'
require 'uri'
require 'legion/json/helper'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module CacheIngest
          extend Legion::Extensions::Definitions
          include Legion::JSON::Helper
          include Helpers::Identities
          extend self

          definition :ingest_cache, mcp_exposed: false

          # Persist the complete local source before optional cognitive projections.
          def ingest_cache(since: nil, skip_bots: true, db_path: nil, imprint_active: false,
                           reader_key: nil, tenant_id: nil, **)
            reader_key ||= settings.dig(:cache_ingest, :reader_key)
            tenant_id ||= settings.dig(:cache_ingest, :tenant_id)
            return { result: { stored: 0, latest_time: nil, error: 'explicit local source account reader_key required' } } if reader_key.to_s.empty?

            opts = {}
            opts[:db_path] = db_path if db_path
            extractor = MicrosoftTeams::LocalCache::Extractor.new(**opts)

            return { result: { stored: 0, skipped: 0, latest_time: nil, error: 'Teams cache not found' } } unless extractor.available?

            # The extractor filters by edits/deletions as well as creation time.
            messages = extractor.extract(since: since, skip_bots: false)
            source_result = Legion::Extensions::MicrosoftTeams::Runners::Storage.record_local_messages(
              messages: messages.map(&:to_h), reader_key: reader_key, tenant_id: tenant_id
            )
            return { result: { stored: 0, latest_time: nil, error: 'local source persistence failed' } } unless source_result[:success]

            projection = cache_project_messages(messages: messages, reader_key: reader_key,
                                                skip_bots: skip_bots, imprint_active: imprint_active)
            latest_time = messages.filter_map { |msg| msg.edited_time || msg.deleted_time || msg.compose_time }.max
            { result: { stored: source_result[:stored], projected: projection[:stored], skipped: projection[:skipped], latest_time: latest_time } }
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          private

          def cache_project_messages(messages:, reader_key:, skip_bots:, imprint_active:)
            counts = { stored: 0, skipped: 0 }
            thread_groups = Hash.new { |h, k| h[k] = [] }
            messages.each do |msg|
              next unless memory_available?
              next if msg.deleted_time || msg.deleted
              next if skip_bots && msg.sender_id.to_s.start_with?('28:')

              result = cache_project_message(msg: msg, reader_key: reader_key, imprint_active: imprint_active)
              next unless result

              if result[:status] == 'completed'
                counts[:stored] += 1
                thread_groups[msg.thread_id] << result[:trace_id] if msg.thread_id
              else
                counts[:skipped] += 1
              end
            end
            coactivate_thread_traces(thread_groups)
            flush_trace_store if counts[:stored].positive?
            counts
          end

          def cache_message_source(msg:, reader_key:)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context_by_key(reader_key: reader_key)
            return unless identity_reader_matches_process?(reader: reader)

            source_id = msg.message_id || msg.client_msg_id || msg.source_record_key
            return if source_id.to_s.empty? || msg.thread_id.to_s.empty?

            source_path = "/local/chats/#{URI.encode_uri_component(msg.thread_id.to_s)}/messages/#{URI.encode_uri_component(source_id.to_s)}"
            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: source_path)
            return unless source[:success] && source.dig(:conversation, :source_kind) == 'local' &&
                          source.dig(:conversation, :external_id) == msg.thread_id &&
                          source.dig(:message, :body) == msg.content &&
                          json_load(json_dump(source.dig(:message, :raw, 'localSource'))) == json_load(json_dump(msg.to_h))

            source
          end

          def cache_source_current?(reader_key:, source_path:, version:)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context_by_key(reader_key: reader_key)
            return false unless identity_reader_matches_process?(reader: reader)

            current = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: source_path)
            current[:success] && current[:source_path] == source_path && current[:version] == version
          end

          def cache_project_message(msg:, reader_key:, imprint_active:)
            projection_status = 'unknown'
            source = cache_message_source(msg: msg, reader_key: reader_key)
            return unless source

            text = strip_html(msg.content)
            return if text.length < 5

            source_path = source.fetch(:source_path)
            version = source.fetch(:version)
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: reader_key, source_key: "#{source_path}:#{version}", projection: 'message_trace'
            )
            return unless claim[:success] && claim[:claimed]

            unless cache_source_current?(reader_key: reader_key, source_path: source_path, version: version)
              projection_status = 'failed'
              return { status: projection_status }
            end

            result = store_message_trace(msg, text, source_path: source_path, source_version: version,
                                         reader_key: reader_key, imprint_active: imprint_active)
            projection_status = cache_trace_status(result: result)
            { status: projection_status, trace_id: result.is_a?(Hash) ? result[:trace_id] : nil }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'CacheIngest#project_message')
            { status: 'unknown' }
          ensure
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: reader_key, source_key: "#{source_path}:#{version}",
                projection: 'message_trace', status: projection_status
              )
            end
          end

          def cache_trace_status(result:)
            return 'unknown' unless result.is_a?(Hash)
            return 'failed' if result[:success] == false

            result[:trace_id].to_s.empty? ? 'unknown' : 'completed'
          end

          def strip_html(html)
            return '' if html.nil? || html.empty?

            html.gsub(/<[^>]+>/, ' ').gsub('&nbsp;', ' ').gsub('&amp;', '&')
                .gsub('&lt;', '<').gsub('&gt;', '>').gsub('&quot;', '"')
                .gsub(/\s+/, ' ').strip
          end

          def memory_available?
            defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def memory_runner
            @memory_runner ||= Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def store_message_trace(msg, text, source_path:, source_version:, reader_key:, imprint_active: false)
            domain_tags = build_domain_tags(msg) + ["source_path:#{source_path}", "reader:#{reader_key}",
                                                    "source_version:#{source_path}=#{source_version}"]

            memory_runner.store_trace(
              type:                :episodic,
              content_payload:     text,
              domain_tags:         domain_tags,
              origin:              :direct_experience,
              confidence:          0.6,
              emotional_valence:   0.1,
              emotional_intensity: 0.2,
              imprint_active:      imprint_active
            )
          end

          def build_domain_tags(msg)
            tags = ['teams']
            if msg.sender
              tags << "sender:#{msg.sender}"
              tags << "peer:#{msg.sender}"
            end
            tags << "thread:#{msg.thread_topic}" if msg.thread_topic
            tags << "thread_id:#{msg.thread_id}" if msg.thread_id
            tags << "thread_type:#{msg.thread_type}" if msg.thread_type
            tags << "msg_id:#{msg.message_id}" if msg.message_id
            tags << "time:#{msg.compose_time}" if msg.compose_time
            tags << "msg_type:#{msg.message_type}" if msg.message_type
            tags
          end

          def flush_trace_store
            store = Legion::Extensions::Agentic::Memory::Trace.shared_store
            store.flush if store.respond_to?(:flush)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'CacheIngest#flush_trace_store')
          end

          # Seed Hebbian coactivation links between messages in the same thread.
          def coactivate_thread_traces(thread_groups)
            return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)

            store = Legion::Extensions::Agentic::Memory::Trace.shared_store
            thread_groups.each_value do |trace_ids|
              next if trace_ids.length < 2

              trace_ids.each_cons(2) do |id_a, id_b|
                store.record_coactivation(id_a, id_b)
              rescue StandardError => e
                handle_exception(e, level: :warn, operation: 'CacheIngest#coactivate_thread_traces',
                                 id_a: id_a, id_b: id_b)
              end
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'CacheIngest#coactivate_thread_traces')
          end
        end
      end
    end
  end
end
