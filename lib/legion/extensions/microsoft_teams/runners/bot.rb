# frozen_string_literal: true

require 'json'
require 'digest'
require 'legion/extensions/microsoft_teams/helpers/client'
require 'legion/extensions/microsoft_teams/runners/conversations'
require 'legion/extensions/microsoft_teams/helpers/identities'
require_relative '../helpers/session_manager'
require_relative '../helpers/subscription_registry'
require_relative '../helpers/trace_retriever'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module Bot
          extend self
          extend Legion::Extensions::Definitions

          %i[handle_message observe_message dispatch_message].each do |method_name|
            definition method_name, mcp_exposed: false
          end

          include Legion::Extensions::MicrosoftTeams::Helpers::Client
          include Legion::Extensions::MicrosoftTeams::Helpers::PromptResolver
          include Legion::Extensions::MicrosoftTeams::Helpers::TraceRetriever
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities

          def send_activity(service_url:, conversation_id:, activity:, **)
            conn = bot_connection(service_url: service_url, **)
            response = conn.post("/v3/conversations/#{URI.encode_uri_component(conversation_id.to_s)}/activities", activity)
            { result: response.body, status: response.status, source_persisted: response.headers['x-legion-source-persisted'] == 'true' }
          end

          def reply_to_activity(service_url:, conversation_id:, activity_id:, text: nil,
                                attachments: [], content_type: 'message', **)
            activity = { type: content_type, text: text }
            activity[:attachments] = attachments unless attachments.empty?
            conn = bot_connection(service_url: service_url, **)
            response = conn.post(
              "/v3/conversations/#{URI.encode_uri_component(conversation_id.to_s)}/activities/#{URI.encode_uri_component(activity_id.to_s)}", activity
            )
            { result: response.body, status: response.status, source_persisted: response.headers['x-legion-source-persisted'] == 'true' }
          end

          def send_text(service_url:, conversation_id:, text:, **)
            send_activity(
              service_url:     service_url,
              conversation_id: conversation_id,
              activity:        { type: 'message', text: text },
              **
            )
          end

          def send_card(service_url:, conversation_id:, card:, **)
            attachment = {
              contentType: 'application/vnd.microsoft.card.adaptive',
              contentUrl:  nil,
              content:     card
            }
            send_activity(
              service_url:     service_url,
              conversation_id: conversation_id,
              activity:        { type: 'message', attachments: [attachment] },
              **
            )
          end

          def create_conversation(service_url:, bot_id:, user_id:, tenant_id: nil, **)
            payload = {
              bot:     { id: bot_id },
              members: [{ id: user_id }],
              isGroup: false
            }
            payload[:tenantId] = tenant_id if tenant_id
            conn = bot_connection(service_url: service_url, **)
            response = conn.post('/v3/conversations', payload)
            { result: response.body }
          end

          def get_conversation_members(service_url:, conversation_id:, **)
            conn = bot_connection(service_url: service_url, **)
            response = conn.get("/v3/conversations/#{URI.encode_uri_component(conversation_id.to_s)}/members")
            { result: response.body }
          end

          def dispatch_message(mode: :direct, **payload)
            case mode.to_s
            when 'observe'
              observe_message(**payload)
            else
              handle_message(**payload)
            end
          end

          def handle_message(chat_id:, conversation_id:, text:, owner_id:, mode: :direct, **opts)
            return { result: :skipped, reason: :historical_or_unresolved_source } unless opts[:live] == true && opts[:source_persisted] == true

            token = opts[:token] || entra_delegated_token
            return { result: :skipped, reason: :reader_unavailable } unless token

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return { result: :skipped, reason: :reader_mismatch } unless reader[:reader_key] && reader[:reader_key] == opts[:reader_key]

            envelope = opts.merge(chat_id: chat_id, conversation_id: conversation_id, text: text, owner_id: owner_id, mode: mode)
            claim = bot_claim_source_projection(projection: :bot_direct, reader: reader, envelope: envelope)
            unless claim[:success] && claim[:claimed]
              return { result: :skipped, reason: :dispatch_not_claimed, dispatch_state: claim[:status],
                       error: claim[:error] }
            end

            opts[:source_path] = claim[:source_path]
            opts[:source_version] = claim[:source_version]
            opts[:token] = token
            reply = bot_prepare_direct_reply(envelope: envelope, reader: reader, source: opts)
            delivery = bot_send_direct_reply(chat_id: chat_id, text: reply[:text], source: opts)
            outcome = delivery[:dispatch_state]
            return { result: reply[:command_result], dispatch_state: outcome } if reply[:command_result]

            bot_record_session_reply(session_id: reply[:session_id], text: reply[:text], reply_result: delivery[:result]) if outcome == 'completed'
            delivery
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'Bot#handle_message')
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: opts[:reader_key], source_key: opts[:source_path], projection: 'bot_direct',
                status: outcome || 'unknown', error: e.class.name
              )
            end
            { result: :failed, dispatch_state: outcome || 'unknown', error: e.class.name }
          end

          def observe_message(chat_id:, owner_id:, text:, from:, peer_name:, timestamp: nil, **opts)
            return { result: :skipped, reason: :observe_disabled } unless observe_enabled?
            return { result: :skipped, reason: :historical_or_unresolved_source } unless opts[:live] == true && opts[:source_persisted] == true

            token = opts[:token] || entra_delegated_token
            return { result: :skipped, reason: :reader_unavailable } unless token

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
            return { result: :skipped, reason: :reader_mismatch } unless reader[:reader_key] && reader[:reader_key] == opts[:reader_key]
            return { result: :skipped, reason: :source_owner_mismatch } unless identity_reader_matches_process?(reader: reader)

            envelope = opts.merge(chat_id: chat_id, text: text, owner_id: owner_id, from: from)
            claim = bot_claim_source_projection(projection: :bot_observe, reader: reader, envelope: envelope)
            unless claim[:success] && claim[:claimed]
              return { result: :skipped, reason: :dispatch_not_claimed, dispatch_state: claim[:status],
                       error: claim[:error] }
            end

            opts[:source_path] = claim[:source_path]
            peer_name = claim[:message][:sender_name]
            from = { id: claim[:message][:sender_external_id], name: peer_name }
            timestamp = claim[:message][:created_at]

            extraction = extract_from_message(text: text, from: from, peer_name: peer_name, owner_id: owner_id)

            observation = { chat_id: chat_id, owner_id: owner_id, text: text, from: from,
                            peer_name: peer_name, extraction: extraction, timestamp: timestamp }
            publication = store_observation(observation: observation, reader_key: opts[:reader_key], source: claim)

            acknowledged = publication.is_a?(Hash) && publication[:success] != false && !publication[:trace_id].to_s.empty?
            status = acknowledged ? 'completed' : 'unknown'
            status = 'failed' if publication.is_a?(Hash) && publication[:success] == false
            finished = Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
              reader_key: opts[:reader_key], source_key: opts[:source_path], projection: 'bot_observe', status: status
            )

            { result: extraction || { raw_text: text }, success: acknowledged && finished[:success],
              dispatch_state: finished[:success] ? status : 'unknown' }
          rescue StandardError => e
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: opts[:reader_key], source_key: opts[:source_path], projection: 'bot_observe', status: 'unknown', error: e.class.name
              )
            end
            handle_exception(e, level: :warn, operation: 'Bot#observe_message')
            { result: :failed, success: false, dispatch_state: 'unknown' }
          end

          private

          def bot_prepare_direct_reply(envelope:, reader:, source:)
            command_result = handle_command(
              text: envelope[:text], owner_id: envelope[:owner_id], chat_id: envelope[:chat_id],
              verified_owner: reader[:subject_id] == envelope[:owner_id], **source
            )
            return { text: command_result[:message], command_result: command_result } if command_result

            session_id = "#{source[:reader_key]}:#{envelope[:conversation_id]}"
            session = session_manager.get_or_create(
              conversation_id: session_id, owner_id: envelope[:owner_id], mode: envelope[:mode],
              reader_key: source[:reader_key], source_conversation_id: envelope[:conversation_id]
            )
            session_manager.add_message(conversation_id: session_id, role: :user, content: envelope[:text],
                                        source_path: source[:source_path], source_version: source[:source_version])
            trace_context = retrieve_trace_context(owner_id: envelope[:owner_id], chat_id: envelope[:chat_id], reader_key: source[:reader_key])
            { text: generate_response(text: envelope[:text], session: session, trace_context: trace_context), session_id: session_id }
          end

          def bot_send_direct_reply(chat_id:, text:, source:)
            reply_result = send_reply(chat_id: chat_id, text: text, token: source[:token], reader_key: source[:reader_key])
            outcome = (200..299).cover?(reply_result[:status].to_i) ? 'completed' : 'failed'
            Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
              reader_key: source[:reader_key], source_key: source[:source_path], projection: 'bot_direct', status: outcome
            )
            { result: reply_result, dispatch_state: outcome }
          end

          def bot_record_session_reply(session_id:, text:, reply_result:)
            session_manager.add_message(conversation_id: session_id, role: :assistant, content: text,
                                        source_path: reply_result[:source_path], source_version: reply_result[:source_version])
            session_manager.touch(conversation_id: session_id)
            session_manager.persist(conversation_id: session_id) if session_manager.should_flush?(conversation_id: session_id)
          end

          def session_manager
            @session_manager ||= Legion::Extensions::MicrosoftTeams::Helpers::SessionManager.new
          end

          def subscription_registry
            @subscription_registry ||= Legion::Extensions::MicrosoftTeams::Helpers::SubscriptionRegistry.new
          end

          def handle_command(text:, owner_id:, chat_id:, verified_owner: false, **)
            stripped = text.strip
            command = /\A(?:
              (?:watch|unwatch|stop\s+watching|pause|resume|prefer)\s+ |
              (?:watching|list|subscriptions|reset\ preferences|preferences|my\ preferences)\z
            )/ix
            if command.match?(stripped) && !verified_owner
              return { command: :denied, success: false,
                       message: 'Only the authenticated Teams account owner can change assistant preferences or subscriptions.' }
            end

            case stripped
            when /\Awatch\s+(.+)/i
              cmd_watch(name: ::Regexp.last_match(1).strip, owner_id: owner_id, chat_id: chat_id, **)
            when /\A(?:stop\s+watching|unwatch)\s+(.+)/i
              cmd_unwatch(name: ::Regexp.last_match(1).strip, owner_id: owner_id)
            when /\A(?:watching|list|subscriptions)\z/i
              cmd_list(owner_id: owner_id)
            when /\Apause\s+(.+)/i
              cmd_pause(name: ::Regexp.last_match(1).strip, owner_id: owner_id)
            when /\Aresume\s+(.+)/i
              cmd_resume(name: ::Regexp.last_match(1).strip, owner_id: owner_id)
            when /\Areset preferences\z/i
              cmd_reset_preferences(owner_id: owner_id)
            when /\Aprefer\s+(.+)/i
              cmd_prefer(value: ::Regexp.last_match(1).strip, owner_id: owner_id)
            when /\A(?:preferences|my preferences)\z/i
              cmd_preferences(owner_id: owner_id)
            end
          end

          def bot_claim_source_projection(projection:, reader:, envelope:)
            reader_key = envelope[:reader_key]
            source_path = envelope[:source_path]
            if reader_key.to_s.empty? || source_path.to_s.empty? || !envelope[:raw_source].is_a?(Hash)
              return { success: false, claimed: false, status: 'unresolved' }
            end

            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: source_path)
            return { success: false, claimed: false, status: 'unauthorized' } unless source[:success]
            unless bot_source_matches_envelope?(projection: projection, reader: reader, envelope: envelope, source: source)
              return { success: false, claimed: false, status: 'rejected', error: :source_mismatch }
            end

            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: reader_key, source_key: source[:source_path], projection: projection.to_s
            )
            claim.merge(source_path: source[:source_path], source_version: source[:version], message: source.fetch(:message))
          end

          def bot_source_matches_envelope?(projection:, reader:, envelope:, source:)
            conversation = source.fetch(:conversation)
            message = source.fetch(:message)
            sender = message[:sender_external_id]
            expected_owner = projection == :bot_direct ? sender : reader[:subject_id]
            return false if sender.to_s.empty? || expected_owner.to_s.empty?
            return false unless conversation[:source_kind] == 'graph' && envelope[:chat_id] == conversation[:external_id] &&
                                envelope[:owner_id] == expected_owner && envelope[:text] == message[:body]
            return false unless envelope[:service_url].nil? && envelope[:activity_id].nil?

            return false if (projection == :bot_direct) && !(envelope[:conversation_id] == envelope[:chat_id] && conversation[:kind] == 'oneOnOne')

            bot_raw_source_matches?(envelope: envelope, message: message)
          end

          def bot_raw_source_matches?(envelope:, message:)
            raw = envelope[:raw_source]
            raw_id = raw['id'] || raw[:id]
            raw_text = raw.dig('body', 'content') || raw.dig(:body, :content)
            raw_sender = raw.dig('from', 'user', 'id') || raw.dig(:from, :user, :id)
            from = envelope[:from]
            envelope_sender = from && (from[:id] || from['id'])
            raw_id == message[:external_id] && raw_text == message[:body] && raw_sender == message[:sender_external_id] &&
              (envelope_sender.nil? || envelope_sender == message[:sender_external_id])
          end

          def generate_response(text:, session:, trace_context: nil)
            return llm_respond(text: text, session: session, trace_context: trace_context) if llm_available?

            "Echo: #{text}"
          end

          def llm_respond(text:, session:, trace_context: nil)
            config = session[:llm_config] || {}
            instructions = session[:system_prompt]
            instructions = "#{instructions}\n\n#{trace_context}" if trace_context && !trace_context.empty?

            response = Legion::LLM.chat( # rubocop:disable Legion/HelperMigration/DirectLlm
              message: [
                { role: 'system', content: instructions },
                { role: 'user', content: text }
              ],
              model:   config[:model],
              intent:  config[:intent],
              caller:  { id: session[:owner_id], extension: 'lex-microsoft_teams', mode: :bot_response }
            )
            response.content
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'Bot#llm_respond')
            'I encountered an error processing your message. Please try again.'
          end

          def retrieve_trace_context(owner_id:, chat_id:, reader_key:)
            return nil unless respond_to?(:retrieve_context, true)

            retrieve_context(owner_id: owner_id, chat_id: chat_id, reader_key: reader_key)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'Bot#retrieve_trace_context') if defined?(handle_exception)
            nil
          end

          def llm_available?
            defined?(Legion::LLM) && Legion::LLM.respond_to?(:chat)
          end

          def send_reply(chat_id:, text:, token:, reader_key:)
            conn = graph_connection(token: token, refresh: true)
            response = conn.post("chats/#{URI.encode_uri_component(chat_id.to_s)}/messages", { body: { contentType: 'text', content: text } })
            persisted = response.headers['x-legion-source-persisted'] == 'true'
            message_id = response.body['id'] if response.body.is_a?(Hash)
            source_path = "/chats/#{URI.encode_uri_component(chat_id.to_s)}/messages/#{URI.encode_uri_component(message_id.to_s)}" if persisted && message_id
            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: source_path) if source_path
            version = source[:version] if source && source[:success]
            { result: response.body, status: response.status, source_persisted: persisted, source_path: source_path, source_version: version }
          end

          def observe_enabled?
            settings.dig(:bot, :observe, :enabled) == true
          end

          def extract_from_message(text:, from:, peer_name:, owner_id: nil)
            return nil unless llm_available?

            prompt = resolve_prompt(mode: :observe)
            context = "#{from[:name] || peer_name} said: #{text}"

            response = Legion::LLM.chat( # rubocop:disable Legion/HelperMigration/DirectLlm
              message: [
                { role: 'system', content: prompt },
                { role: 'user', content: context }
              ],
              caller:  { id: owner_id, extension: 'lex-microsoft_teams', mode: :observe }
            )
            parse_extraction(response.content)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'Bot#extract_from_message')
            nil
          end

          def parse_extraction(content)
            parsed = json_load(content)
            parsed if parsed.is_a?(Hash)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'Bot#parse_extraction')
            { summary: content }
          end

          def store_observation(observation:, reader_key:, source:)
            return { success: false, error: :memory_unavailable } unless memory_available?

            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context_by_key(reader_key: reader_key)
            return { success: false, error: :source_owner_mismatch } unless identity_reader_matches_process?(reader: reader)

            source_path = source[:source_path]
            source_version = source[:source_version]

            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: source_path)
            return { success: false, error: :source_version_changed } unless source[:success] && source_version && source[:version] == source_version

            memory_runner.store_trace(
              type:            :episodic,
              content_payload: json_dump(observation.merge(type: :observed_message, reader_key: reader_key, source_path: source_path)),
              domain_tags:     ['teams', 'observed', "peer:#{observation[:peer_name]}", "chat:#{observation[:chat_id]}", "reader:#{reader_key}",
                                "source_path:#{source_path}", "source_version:#{source_path}=#{source_version}"],
              origin:          :direct_experience,
              confidence:      0.6
            )
          end

          def memory_available?
            defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def memory_runner
            @memory_runner ||= Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def cmd_watch(name:, owner_id:, token: nil, **)
            resolution = Legion::Extensions::MicrosoftTeams::Runners::Conversations.get_recent_conversation(
              person: name, scope: 'direct', limit: 1, token: token
            )
            unless resolution[:success]
              return { command: :watch, success: false, error: resolution[:status],
                       message: "Could not select a direct chat with '#{name}' (#{resolution[:status]}). Use a full name or email." }
            end

            subscription_registry.subscribe(
              owner_id: owner_id, chat_id: resolution.fetch(:conversation).fetch(:external_id), peer_name: name
            )
            { command: :watch, success: true,
              message: "Now watching your conversation with #{name}." }
          end

          def cmd_unwatch(name:, owner_id:)
            sub = subscription_registry.find_by_peer_name(owner_id: owner_id, peer_name: name)
            return { command: :unwatch, success: false, message: "No subscription found for '#{name}'." } unless sub

            subscription_registry.unsubscribe(owner_id: owner_id, chat_id: sub[:chat_id])
            { command: :unwatch, success: true,
              message: "Stopped watching #{name}." }
          end

          def cmd_list(owner_id:)
            subs = subscription_registry.list(owner_id: owner_id)
            return { command: :list, success: true, message: 'No active subscriptions.' } if subs.empty?

            lines = subs.map do |s|
              status = s[:enabled] ? 'active' : 'paused'
              "- #{s[:peer_name]} (#{status})"
            end
            { command: :list, success: true,
              message: "Subscriptions:\n#{lines.join("\n")}" }
          end

          def cmd_pause(name:, owner_id:)
            sub = subscription_registry.find_by_peer_name(owner_id: owner_id, peer_name: name)
            return { command: :pause, success: false, message: "No subscription found for '#{name}'." } unless sub

            subscription_registry.pause(owner_id: owner_id, chat_id: sub[:chat_id])
            { command: :pause, success: true, message: "Paused watching #{name}." }
          end

          def cmd_resume(name:, owner_id:)
            sub = subscription_registry.find_by_peer_name(owner_id: owner_id, peer_name: name)
            return { command: :resume, success: false, message: "No subscription found for '#{name}'." } unless sub

            subscription_registry.resume(owner_id: owner_id, chat_id: sub[:chat_id])
            { command: :resume, success: true, message: "Resumed watching #{name}." }
          end

          def cmd_prefer(value:, owner_id:)
            return preference_not_available unless preference_profile_available?

            domain = resolve_preference_domain(value)
            unless domain
              return { command: :prefer, success: false,
                       message: "Unknown preference '#{value}'. " \
                                'Try: concise, detailed, verbose, terse, casual, formal, plain, markdown, deep, high_level.' }
            end

            result = Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_preference(
              owner_id: owner_id, domain: domain, value: value, source: 'explicit'
            )

            if result[:stored]
              { command: :prefer, success: true, message: "Preference set: #{domain} = #{value}." }
            else
              { command: :prefer, success: false, message: "Could not save preference: #{result[:reason]}" }
            end
          end

          def cmd_preferences(owner_id:)
            return preference_not_available unless preference_profile_available?

            profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.resolve(owner_id: owner_id)
            lines = []
            lines << "- verbosity: #{profile[:verbosity]}"
            lines << "- tone: #{profile[:tone]}"
            lines << "- format: #{profile[:format]}"
            lines << "- technical_depth: #{profile[:technical_depth]}"
            lines << "- sources: #{profile[:sources].join(', ')}"

            { command: :preferences, success: true,
              message: "Current preferences:\n#{lines.join("\n")}" }
          end

          def cmd_reset_preferences(owner_id:)
            return preference_not_available unless preference_profile_available?

            Legion::Extensions::Mesh::Helpers::PreferenceProfile.clear_preferences(
              owner_id: owner_id, source: 'explicit'
            )
            { command: :reset_preferences, success: true,
              message: 'Explicit preferences cleared. Using observed/default preferences.' }
          end

          def preference_profile_available?
            defined?(Legion::Extensions::Mesh::Helpers::PreferenceProfile)
          end

          def preference_not_available
            { command: :prefer, success: false, message: 'Preference system not available.' }
          end

          def resolve_preference_domain(value)
            return nil unless preference_profile_available?

            Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES.each do |domain, values|
              return domain if values.include?(value.downcase.to_sym)
            end
            nil
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)
        end
      end
    end
  end
end
