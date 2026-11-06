# frozen_string_literal: true

require 'uri'
require 'legion/logging/helper'
require 'legion/extensions/microsoft_teams/runners/storage'

module Legion
  module Extensions
    module MicrosoftTeams
      module Helpers
        module TraceRetriever
          include Legion::Logging::Helper

          MAX_TRACE_TOKENS = 2000
          MAX_TRACES = 20

          def retrieve_context(owner_id:, reader_key:, chat_id: nil, **)
            log.debug("TraceRetriever#retrieve_context owner_id=#{owner_id} chat_id=#{chat_id}")
            return nil if reader_key.to_s.empty? || chat_id.to_s.empty?
            return nil unless memory_trace_available?

            traces = retrieve_reader_traces(reader_key: reader_key, conversation_id: chat_id)

            ranked = rank_traces(traces: traces)
            format_trace_context(traces: ranked.first(MAX_TRACES))
          rescue StandardError => e
            log_trace_error('retrieve_context', e)
            nil
          end

          private

          def retrieve_reader_traces(reader_key:, conversation_id:)
            return [] if conversation_id.to_s.empty?

            store = shared_trace_store
            return [] unless store

            reader_tag = "reader:#{reader_key}"
            traces = store.retrieve_by_domain(reader_tag, min_strength: 0.1, limit: MAX_TRACES)
            paths = traces.flat_map do |trace|
              Array(trace[:domain_tags]).filter_map { |tag| tag.delete_prefix('source_path:') if tag.start_with?('source_path:') }
            end.uniq
            return [] if paths.empty?

            access = Legion::Extensions::MicrosoftTeams::Runners::Storage.authorized_sources(reader_key: reader_key, source_paths: paths)
            matches = access.fetch(:matches, {})
            visible_versions = trace_visible_versions(reader_key: reader_key, conversation_id: conversation_id, matches: matches)
            traces.select do |trace|
              tags = Array(trace[:domain_tags])
              sources = tags.filter_map { |tag| tag.delete_prefix('source_path:') if tag.start_with?('source_path:') }
              versions = tags.filter_map do |tag|
                tag.delete_prefix('source_version:').split('=', 2) if tag.start_with?('source_version:')
              end.to_h
              tags.include?(reader_tag) && sources.any? && sources.all? do |path|
                visible_versions[path] && versions[matches[path]] == visible_versions[path]
              end
            end
          end

          def trace_visible_versions(reader_key:, conversation_id:, matches:)
            prefix = "/chats/#{URI.encode_uri_component(conversation_id.to_s)}/messages/"
            matches.filter_map do |original, canonical|
              next unless canonical.start_with?(prefix)

              source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: canonical)
              next unless source[:success] && source[:version]
              next unless trace_direct_source?(source: source, conversation_id: conversation_id)

              [original, source[:version]]
            end.to_h
          end

          def trace_direct_source?(source:, conversation_id:)
            conversation = source.fetch(:conversation)
            return false unless conversation[:external_id] == conversation_id && conversation[:kind] == 'oneOnOne' &&
                                conversation[:source_kind] == 'graph'

            message = source.fetch(:message)
            raw = message.fetch(:raw, {})
            return false if message[:recipient_id] || raw['recipient'] || raw['policyViolation']

            !raw['@odata.type'].to_s.include?('targeted')
          end

          def rank_traces(traces:)
            seen = Set.new
            unique = traces.select { |t| seen.add?(t[:trace_id]) }

            unique.sort_by { |t| [-(t[:strength] || 0.0), -t[:last_reinforced].to_f] }
          end

          def format_trace_context(traces:)
            return nil if traces.empty?

            lines = ['## Organizational Context (from memory)']
            token_estimate = 0

            traces.each do |trace|
              line = format_single_trace(trace)
              next unless line

              line_tokens = line.length / 4
              break if token_estimate + line_tokens > MAX_TRACE_TOKENS

              lines << line
              token_estimate += line_tokens
            end

            return nil if lines.size <= 1

            lines.join("\n")
          end

          def format_single_trace(trace)
            type = trace[:trace_type] || :unknown
            content = trace[:content_payload].to_s
            content = "#{content[0, 200]}..." if content.length > 200

            tags = (trace[:domain_tags] || []).join(', ')
            age = trace_age_label(trace[:created_at] || trace[:last_reinforced])

            "- [#{type}] #{content} (#{age}, tags: #{tags})"
          rescue StandardError => e
            log_trace_error('format_single_trace', e)
            nil
          end

          def trace_age_label(timestamp)
            return 'unknown age' unless timestamp

            seconds = Time.now - (timestamp.is_a?(Time) ? timestamp : Time.parse(timestamp.to_s))
            case seconds
            when 0..3600 then 'just now'
            when 3600..86_400 then "#{(seconds / 3600).to_i}h ago"
            when 86_400..604_800 then "#{(seconds / 86_400).to_i}d ago"
            else "#{(seconds / 604_800).to_i}w ago"
            end
          rescue StandardError => e
            log_trace_error('trace_age_label', e)
            'unknown age'
          end

          def memory_trace_available?
            defined?(Legion::Extensions::Agentic::Memory::Trace)
          end

          def shared_trace_store
            return nil unless defined?(Legion::Extensions::Agentic::Memory::Trace) &&
                              Legion::Extensions::Agentic::Memory::Trace.respond_to?(:shared_store)

            Legion::Extensions::Agentic::Memory::Trace.shared_store
          end

          def log_trace_error(method, error)
            handle_exception(error, level: :warn, operation: "TraceRetriever##{method}")
          end
        end
      end
    end
  end
end
