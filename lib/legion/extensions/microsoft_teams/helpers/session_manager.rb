# frozen_string_literal: true

require_relative 'prompt_resolver'
require_relative 'trace_retriever'
require_relative 'identities'
require 'legion/json/helper'

module Legion
  module Extensions
    module MicrosoftTeams
      module Helpers
        class SessionManager
          include Legion::JSON::Helper

          include PromptResolver
          include TraceRetriever
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities
          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          DEFAULT_FLUSH_THRESHOLD = 20
          DEFAULT_IDLE_TIMEOUT = 900
          DEFAULT_MAX_RECENT = 5

          def initialize(flush_threshold: nil, idle_timeout: nil, max_recent: nil)
            @sessions = {}
            @flush_threshold = flush_threshold || settings_val(:flush_threshold, DEFAULT_FLUSH_THRESHOLD)
            @idle_timeout = idle_timeout || settings_val(:idle_timeout, DEFAULT_IDLE_TIMEOUT)
            @max_recent = max_recent || settings_val(:max_recent_messages, DEFAULT_MAX_RECENT)
          end

          def get_or_create(conversation_id:, owner_id:, mode:, reader_key: nil, source_conversation_id: nil)
            return @sessions[conversation_id] if @sessions.key?(conversation_id)

            session = {
              owner_id:               owner_id,
              reader_key:             reader_key,
              source_conversation_id: source_conversation_id,
              mode:                   mode,
              message_count:          0,
              last_active:            Time.now,
              messages:               [],
              system_prompt:          resolve_prompt(mode: mode, owner_id: owner_id),
              llm_config:             resolve_llm_config
            }

            seed = trace_seed_for(owner_id: owner_id, reader_key: reader_key, conversation_id: source_conversation_id)
            session[:trace_seed] = seed if seed

            @sessions[conversation_id] = session
          end

          def refresh_prompt(conversation_id:)
            return nil unless @sessions.key?(conversation_id)

            session = @sessions[conversation_id]
            session[:system_prompt] = resolve_prompt(
              mode: session[:mode], owner_id: session[:owner_id]
            )
            session[:system_prompt]
          end

          def touch(conversation_id:)
            return unless @sessions.key?(conversation_id)

            @sessions[conversation_id][:message_count] += 1
            @sessions[conversation_id][:last_active] = Time.now
          end

          def add_message(conversation_id:, role:, content:, source_path: nil, source_version: nil)
            return unless @sessions.key?(conversation_id)

            @sessions[conversation_id][:messages] << { role: role, content: content, at: Time.now, source_path: source_path, source_version: source_version }
          end

          def recent_messages(conversation_id:, count: nil)
            return [] unless @sessions.key?(conversation_id)

            msgs = @sessions[conversation_id][:messages]
            msgs.last(count || @max_recent)
          end

          def should_flush?(conversation_id:)
            return false unless @sessions.key?(conversation_id)

            @sessions[conversation_id][:message_count] >= @flush_threshold
          end

          def persist(conversation_id:)
            return unless @sessions.key?(conversation_id)

            session = @sessions[conversation_id]
            result = store_session_to_memory(conversation_id: conversation_id, session: session)
            session[:message_count] = 0
            result
          end

          def flush_idle(timeout: nil)
            timeout ||= @idle_timeout
            cutoff = Time.now - timeout
            flushed = []

            @sessions.each do |conv_id, session|
              next unless session[:last_active] < cutoff

              persist(conversation_id: conv_id)
              flushed << conv_id
            end

            flushed.each { |conv_id| @sessions.delete(conv_id) }
            flushed
          end

          def shutdown
            @sessions.each_key { |conv_id| persist(conversation_id: conv_id) }
            @sessions.clear
          end

          def active_sessions
            @sessions.size
          end

          private

          def store_session_to_memory(conversation_id:, session:)
            return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
            return if session[:reader_key].to_s.empty?

            recent = session[:messages].last(@max_recent)
            versions = recent.map { |message| [message[:source_path], message[:source_version]] }
            return unless session_sources_authorized?(session: session, versions: versions)

            source_key = "session:#{session[:source_conversation_id]}:#{Digest::SHA256.hexdigest(json_dump(versions))}"
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: session[:reader_key], source_key: source_key, projection: 'bot_session'
            )
            return unless claim[:success] && claim[:claimed]

            unless session_sources_current?(reader_key: session[:reader_key], versions: versions)
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: session[:reader_key], source_key: source_key, projection: 'bot_session', status: 'failed'
              )
              return
            end

            log.debug("SessionManager#store_session_to_memory conversation_id=#{conversation_id}")
            result = session_publish_trace(session: session, recent: recent, versions: versions)
            status = session_trace_status(result: result)
            Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
              reader_key: session[:reader_key], source_key: source_key, projection: 'bot_session', status: status
            )
            log.info("SessionManager: session trace #{status} conversation_id=#{conversation_id}")
            { success: status == 'completed', status: status }
          rescue StandardError => e
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: session[:reader_key], source_key: source_key, projection: 'bot_session', status: 'unknown', error: e.class.name
              )
            end
            handle_exception(e, level: :error, operation: 'SessionManager#store_session_to_memory',
                             conversation_id: conversation_id)
            { success: false, status: 'unknown' }
          end

          def session_sources_authorized?(session:, versions:)
            return false if versions.empty? || versions.any? { |path, version| path.to_s.empty? || !version }

            paths = versions.map(&:first)
            access = Legion::Extensions::MicrosoftTeams::Runners::Storage.authorized_sources(
              reader_key: session[:reader_key], source_paths: paths
            )
            return false unless paths.all? { |path| access.fetch(:matches, {}).key?(path) }

            session_sources_current?(reader_key: session[:reader_key], versions: versions)
          end

          def session_sources_current?(reader_key:, versions:)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context_by_key(reader_key: reader_key)
            return false unless identity_reader_matches_process?(reader: reader)

            versions.all? do |path, version|
              source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: path)
              source[:success] && source[:version] == version
            end
          end

          def session_publish_trace(session:, recent:, versions:)
            paths = versions.map(&:first)
            memory_runner.store_trace(
              type:            :episodic,
              content_payload: json_dump({
                                           type:            :bot_session,
                                           conversation_id: session[:source_conversation_id],
                                           reader_key:      session[:reader_key],
                                           owner_id:        session[:owner_id],
                                           recent_messages: recent,
                                           message_count:   session[:message_count],
                                           last_active:     session[:last_active].iso8601
                                         }),
              domain_tags:     ['teams', 'bot-session', "reader:#{session[:reader_key]}",
                                "conv:#{session[:source_conversation_id]}", *paths.uniq.map { |path| "source_path:#{path}" },
                                *versions.uniq.map { |path, version| "source_version:#{path}=#{version}" }],
              origin:          :direct_experience,
              confidence:      0.8
            )
          end

          def session_trace_status(result:)
            return 'unknown' unless result.is_a?(Hash)
            return 'failed' if result[:success] == false

            result[:trace_id].to_s.empty? ? 'unknown' : 'completed'
          end

          def memory_runner
            @memory_runner ||= Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def trace_seed_for(owner_id:, reader_key:, conversation_id:)
            return nil if reader_key.to_s.empty?

            profile_traces = retrieve_reader_traces(reader_key: reader_key, conversation_id: conversation_id)
            return nil if profile_traces.empty?

            profile_traces.first(@max_recent).map { |trace| { type: trace[:trace_type], content: trace[:content_payload].to_s[0, 200] } }
          rescue StandardError => e
            if defined?(handle_exception)
              handle_exception(e, level: :warn, operation: 'SessionManager#trace_seed_for',
                               owner_id: owner_id)
            end
            nil
          end

          def settings_val(key, default)
            settings.fetch(:bot, {}).fetch(:session, {}).fetch(key, default)
          end
        end
      end
    end
  end
end
