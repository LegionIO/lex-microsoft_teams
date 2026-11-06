# frozen_string_literal: true

require 'legion/json/helper'
require 'digest'
require 'legion/extensions/microsoft_teams/errors'
require 'legion/extensions/microsoft_teams/helpers/client'
require 'legion/extensions/microsoft_teams/helpers/permission_guard'
require 'legion/extensions/microsoft_teams/helpers/identities'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module ApiIngest
          extend Legion::Extensions::Definitions
          include Legion::JSON::Helper
          include Helpers::Client
          include Helpers::PermissionGuard
          include Helpers::Identities
          extend self

          definition :ingest_api, mcp_exposed: false

          def ingest_api(token:, top_people: 15, message_depth: 50, skip_bots: true, imprint_active: false, **)
            log.debug("ApiIngest#ingest_api top_people=#{top_people} message_depth=#{message_depth}")
            return error_result('no token provided') unless token && !token.empty?

            @fetch_failures = 0

            people = fetch_top_people(token: token, top: top_people)
            log.debug("ApiIngest: fetched #{people.size} top people")

            chats = fetch_one_on_one_chats(token: token)
            log.debug("ApiIngest: fetched #{chats.size} oneOnOne chats")
            return error_result('no 1:1 chats found') if chats.empty?

            conn = graph_connection(token: token, refresh: true)
            chat_index = build_chat_member_index(conn: conn, chats: chats)
            token_hash = Digest::SHA256.hexdigest(token)
            # Finish durable source retrieval before any optional projection can fail.
            chat_messages = chats.to_h do |chat|
              [chat['id'], fetch_chat_messages(conn: conn, chat_id: chat['id'], depth: message_depth)]
            end
            projection = { stored: 0, skipped: 0, people_ingested: 0 }
            thread_groups = Hash.new { |h, k| h[k] = [] }
            person_texts = Hash.new { |h, k| h[k] = [] }
            options = { token_hash: token_hash, skip_bots: skip_bots, imprint_active: imprint_active }
            graph_project_chats(chats: chats, chat_messages: chat_messages, people: people, chat_index: chat_index,
                                counts: projection, thread_groups: thread_groups, person_texts: person_texts, options: options)
            stored = projection[:stored]
            skipped = projection[:skipped]
            people_ingested = projection[:people_ingested]
            source_messages = chat_messages.values.sum(&:length)

            coactivate_thread_traces(thread_groups)
            flush_trace_store if stored.positive?
            apollo_results = publish_to_apollo(person_texts, token_hash: token_hash) if stored.positive?

            { result: { stored: stored, source_messages: source_messages, skipped: skipped, people_ingested: people_ingested,
                        people_found: people.length, chats_found: chats.length,
                        fetch_failures: @fetch_failures,
                        apollo: apollo_results } }
          # rubocop:disable Legion/RescueLogging/NoCapture
          # Re-raise unlogged: surface the typed throttle to the caller (the
          # ApiIngest actor) so it can defer its next scheduled run by the
          # advertised retry_after. The throttle is already logged at the
          # middleware/circuit layer; folding it into an error result here
          # would hide the one signal the actor needs to stop re-charging
          # the shared Graph circuit on its fixed interval.
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ApiIngest#ingest_api')
            { result: { stored: stored || 0, skipped: skipped || 0,
                        fetch_failures: @fetch_failures || 0, error: e.message } }
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)

          MAX_CHAT_PAGES = 10
          CHAT_TYPE_PRIORITY = { 'oneOnOne' => 0, 'group' => 1, 'meeting' => 2 }.freeze

          private

          def graph_project_chats(chats:, chat_messages:, people:, chat_index:, counts:, thread_groups:, person_texts:, options:)
            chats.each do |chat|
              person = people.find { |candidate| find_chat_for_person_indexed(person: candidate, chat_index: chat_index) == chat } || {}
              next unless memory_available?

              before = counts[:stored]
              chat_messages.fetch(chat['id']).each do |msg|
                result = graph_project_message(msg: msg, chat_id: chat['id'], **options)
                next unless result

                if result[:status] == 'completed'
                  counts[:stored] += 1
                  thread_groups[chat['id']] << result[:trace_id]
                  person_texts[[result[:reader_key], person['displayName']]] << result[:lineage]
                else
                  counts[:skipped] += 1
                end
              end
              counts[:people_ingested] += 1 if counts[:stored] > before
            end
          end

          def graph_message_source(msg:, chat_id:, token_hash:)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: token_hash)
            return unless identity_reader_matches_process?(reader: reader)

            reader_key = reader.fetch(:reader_key)
            source_path = "/chats/#{URI.encode_uri_component(chat_id.to_s)}/messages/#{URI.encode_uri_component(msg['id'].to_s)}"
            source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(reader_key: reader_key, source_path: source_path)
            return unless source[:success] && source.dig(:conversation, :source_kind) == 'graph' &&
                          source.dig(:conversation, :external_id) == chat_id &&
                          source.dig(:message, :raw) == msg && source.dig(:message, :body) == msg.dig('body', 'content')

            { reader_key: reader_key, source_path: source.fetch(:source_path), version: source.fetch(:version) }
          end

          def graph_project_message(msg:, chat_id:, token_hash:, skip_bots:, imprint_active:)
            projection_status = 'unknown'
            return if skip_bots && bot_message_graph?(msg)
            return if msg['deletedDateTime'] || !msg['id']

            text = extract_body_text(msg)
            return if text.length < 5

            source = graph_message_source(msg: msg, chat_id: chat_id, token_hash: token_hash)
            return unless source

            reader_key, source_path, version = source.values_at(:reader_key, :source_path, :version)
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
              reader_key: reader_key, source_key: "#{source_path}:#{version}", projection: 'message_trace'
            )
            return { status: 'skipped' } unless claim[:success] && claim[:claimed]

            lineage = { source_path: source_path, version: version }
            unless graph_projection_sources_current?(token_hash: token_hash, reader_key: reader_key, sources: [lineage])
              projection_status = 'failed'
              return { status: projection_status }
            end

            result = store_graph_message(msg, text, chat_id,
                                         content_hash: Digest::SHA256.hexdigest(json_dump([reader_key, source_path])),
                                         reader_key: reader_key, source_path: source_path, source_version: version, imprint_active: imprint_active)
            projection_status = graph_trace_status(result: result)
            { status: projection_status, trace_id: result.is_a?(Hash) ? result[:trace_id] : nil,
              reader_key: reader_key, lineage: lineage.merge(text: text) }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#project_message')
            { status: 'unknown' }
          ensure
            if claim && claim[:claimed]
              Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                reader_key: reader_key, source_key: "#{source_path}:#{version}", projection: 'message_trace', status: projection_status
              )
            end
          end

          def graph_trace_status(result:)
            return 'unknown' unless result.is_a?(Hash)
            return 'failed' if result[:success] == false

            result[:trace_id].to_s.empty? ? 'unknown' : 'completed'
          end

          def graph_apollo_status(result:)
            return 'unknown' unless result.is_a?(Hash)
            return 'completed' if result[:success] == true

            result[:success] == false ? 'failed' : 'unknown'
          end

          def fetch_top_people(token:, top:)
            log.debug("ApiIngest#fetch_top_people top=#{top}")
            return [] if permission_denied?('/me/people')

            conn = graph_connection(token: token, refresh: true)
            resp = conn.get('me/people', { '$top' => top })

            log.debug("ApiIngest: fetch_top_people status=#{resp.status} count=#{(resp.body || {}).fetch('value', []).size}")
            unless (200..299).cover?(resp.status)
              error_code = resp.body&.dig('error', 'code')
              log.warn('[microsoft_teams][api_ingest] fetch_top_people non-2xx: ' \
                       "status=#{resp.status} error_code=#{error_code}")
              record_denial('/me/people', resp.body&.dig('error', 'message') || 'Forbidden') if resp.status == 403
              @fetch_failures = (@fetch_failures || 0) + 1
              return []
            end

            people = (resp.body || {}).fetch('value', [])
            people.sort_by { |p| -(p.dig('scoredEmailAddresses', 0, 'relevanceScore') || 0) }
          # rubocop:disable Legion/RescueLogging/NoCapture
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#fetch_top_people')
            @fetch_failures = (@fetch_failures || 0) + 1
            []
          end

          def fetch_one_on_one_chats(token:)
            conn = graph_connection(token: token, refresh: true)
            all_chats = []
            url = 'me/chats'
            params = { '$top' => 50 }
            pages = 0

            MAX_CHAT_PAGES.times do
              resp = conn.get(url, params)

              unless (200..299).cover?(resp.status)
                error_code = resp.body&.dig('error', 'code')
                log.warn('[microsoft_teams][api_ingest] fetch_one_on_one_chats non-2xx: ' \
                         "status=#{resp.status} error_code=#{error_code}")
                @fetch_failures = (@fetch_failures || 0) + 1
                break
              end

              body = resp.body || {}
              chats = body.fetch('value', [])
              all_chats.concat(chats)
              pages += 1

              next_link = body['@odata.nextLink']
              break unless next_link

              url = next_link
              params = {}
            end

            allowed_types = %w[oneOnOne group meeting]
            filtered = all_chats.select { |c| allowed_types.include?(c['chatType']) }
            log.info("ApiIngest: fetched #{all_chats.size} chats (#{pages} pages), #{filtered.size} eligible (1:1/group/meeting)")
            filtered
          # rubocop:disable Legion/RescueLogging/NoCapture
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#fetch_one_on_one_chats')
            @fetch_failures = (@fetch_failures || 0) + 1
            []
          end

          def build_chat_member_index(conn:, chats:)
            by_email = {}
            by_user_id = {}
            by_name = {}

            sorted = chats.sort_by { |c| CHAT_TYPE_PRIORITY[c['chatType']] || 99 }
            sorted.each do |chat|
              members = (conn.get("chats/#{URI.encode_uri_component(chat['id'].to_s)}/members").body || {}).fetch('value', [])
              members.each do |m|
                email = m['email']&.downcase
                alt_email = m.dig('additionalData', 'email')&.downcase
                uid = m['userId']
                name = m['displayName']&.downcase

                by_email[email] ||= chat if email
                by_email[alt_email] ||= chat if alt_email
                by_user_id[uid] ||= chat if uid
                by_name[name] ||= chat if name
              end
            end

            { email: by_email, user_id: by_user_id, name: by_name }
          # rubocop:disable Legion/RescueLogging/NoCapture
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#build_chat_member_index')
            @fetch_failures = (@fetch_failures || 0) + 1
            { email: {}, user_id: {}, name: {} }
          end

          def find_chat_for_person_indexed(person:, chat_index:)
            email = person.dig('scoredEmailAddresses', 0, 'address')&.downcase
            chat_index[:email][email] if email
          end

          def fetch_chat_messages(conn:, chat_id:, depth: 50)
            params = { '$top' => depth, '$orderby' => 'createdDateTime desc' }

            resp = conn.get("chats/#{URI.encode_uri_component(chat_id.to_s)}/messages", params)

            unless (200..299).cover?(resp.status)
              error_code = resp.body&.dig('error', 'code')
              log.warn('[microsoft_teams][api_ingest] fetch_chat_messages non-2xx: ' \
                       "chat_id=#{chat_id} status=#{resp.status} error_code=#{error_code}")
              @fetch_failures = (@fetch_failures || 0) + 1
              return []
            end

            messages = (resp.body || {}).fetch('value', [])
            log.debug("ApiIngest: fetch_messages chat=#{chat_id} count=#{messages.size}")
            messages
          # rubocop:disable Legion/RescueLogging/NoCapture
          rescue Errors::Throttled
            raise
            # rubocop:enable Legion/RescueLogging/NoCapture
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#fetch_chat_messages',
                             chat_id: chat_id)
            @fetch_failures = (@fetch_failures || 0) + 1
            []
          end

          def extract_body_text(msg)
            html = msg.dig('body', 'content') || ''
            strip_html(html)
          end

          def strip_html(html)
            return '' if html.nil? || html.empty?

            html.gsub(/<[^>]+>/, ' ').gsub('&nbsp;', ' ').gsub('&amp;', '&')
                .gsub('&lt;', '<').gsub('&gt;', '>').gsub('&quot;', '"')
                .gsub(/\s+/, ' ').strip
          end

          def bot_message_graph?(msg)
            app = msg.dig('from', 'application')
            return true if app && app['id']

            user_type = msg.dig('from', 'user', 'userIdentityType')
            %w[anonymousGuest azureCommunicationServicesUser].include?(user_type)
          end

          def store_graph_message(msg, text, chat_id, content_hash:, reader_key:, source_path:, source_version:, imprint_active: false)
            sender = msg.dig('from', 'user', 'displayName') || 'Unknown'
            compose_time = msg['createdDateTime']

            domain_tags = build_graph_domain_tags(sender: sender, chat_id: chat_id,
                                                  compose_time: compose_time, content_hash: content_hash,
                                                  message_id: msg['id'])
            domain_tags.push("reader:#{reader_key}", "source_path:#{source_path}", "source_version:#{source_path}=#{source_version}")

            memory_runner.store_trace(
              type:                :episodic,
              content_payload:     text,
              domain_tags:         domain_tags,
              origin:              :direct_experience,
              confidence:          0.7,
              emotional_valence:   0.1,
              emotional_intensity: 0.2,
              imprint_active:      imprint_active
            )
          end

          def build_graph_domain_tags(sender:, chat_id:, compose_time:, content_hash:, message_id:)
            tags = %w[teams graph_api]
            tags << "sender:#{sender}"
            tags << "peer:#{sender}"
            tags << "chat_id:#{chat_id}" if chat_id
            tags << "hash:#{content_hash}" if content_hash
            tags << "time:#{compose_time}" if compose_time
            tags << "msg_id:#{message_id}" if message_id
            tags
          end

          def memory_available?
            defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def memory_runner
            @memory_runner ||= Object.new.extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
          end

          def flush_trace_store
            store = Legion::Extensions::Agentic::Memory::Trace.shared_store
            store.flush if store.respond_to?(:flush)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#flush_trace_store')
          end

          def coactivate_thread_traces(thread_groups)
            return unless defined?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)

            store = Legion::Extensions::Agentic::Memory::Trace.shared_store
            thread_groups.each_value do |trace_ids|
              next if trace_ids.length < 2

              trace_ids.each_cons(2) do |id_a, id_b|
                store.record_coactivation(id_a, id_b)
              rescue StandardError => e
                handle_exception(e, level: :warn, operation: 'ApiIngest#coactivate_thread_traces',
                                 id_a: id_a, id_b: id_b)
              end
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#coactivate_thread_traces')
          end

          def graph_projection_sources_current?(token_hash:, reader_key:, sources:)
            reader = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: token_hash)
            return false unless reader[:reader_key] == reader_key && identity_reader_matches_process?(reader: reader)

            sources.all? do |entry|
              source = Legion::Extensions::MicrosoftTeams::Runners::Storage.source_message(
                reader_key: reader_key, source_path: entry[:source_path]
              )
              source[:success] && source[:source_path] == entry[:source_path] && source[:version] == entry[:version]
            end
          end

          def publish_to_apollo(person_texts, token_hash:)
            return { skipped: true, reason: :apollo_unavailable } unless apollo_available?

            ingested = 0
            entities_found = 0
            knowledge_runner = apollo_knowledge_runner

            person_texts.each do |(reader_key, person_name), texts|
              claim = nil
              projection_status = 'unknown'
              next unless graph_projection_sources_current?(token_hash: token_hash, reader_key: reader_key, sources: texts)

              combined = texts.map { |entry| entry[:text] }.join("\n\n")
              source_paths = texts.map { |entry| entry[:source_path] }
              source_versions = texts.to_h { |entry| [entry[:source_path], entry[:version]] }
              lineage_tags = source_versions.flat_map { |path, version| ["source_path:#{path}", "source_version:#{path}=#{version}"] }
              next if combined.length < 20

              source_key = "observations:#{Digest::SHA256.hexdigest(json_dump([person_name, source_versions.sort]))}"
              claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
                reader_key: reader_key, source_key: source_key, projection: 'apollo_observation'
              )
              next unless claim[:success] && claim[:claimed]
              next unless graph_projection_sources_current?(token_hash: token_hash, reader_key: reader_key, sources: texts)

              result = knowledge_runner.handle_ingest(
                content:         "Conversation observations from #{person_name}: #{combined[0, 2000]}",
                content_type:    :observation,
                tags:            ['teams', 'graph_api', "peer:#{person_name}", "reader:#{reader_key}"] + lineage_tags,
                source_agent:    'teams-api-ingest',
                source_provider: 'microsoft',
                source_channel:  'teams_graph_api',
                access_scope:    'private',
                context:         { reader_key: reader_key, source_paths: source_paths, source_versions: source_versions,
                                   person: person_name, message_count: texts.length }
              )
              projection_status = graph_apollo_status(result: result)
              ingested += 1 if projection_status == 'completed'

              entity_result = extract_and_ingest_entities(combined, person_name, knowledge_runner,
                                                          reader_key: reader_key, token_hash: token_hash, sources: texts)
              entities_found += entity_result[:count] if entity_result[:success]
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: 'ApiIngest#publish_observation')
            ensure
              if claim && claim[:claimed]
                Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                  reader_key: reader_key, source_key: source_key,
                  projection: 'apollo_observation', status: projection_status
                )
              end
            end

            { ingested: ingested, entities_found: entities_found }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#publish_to_apollo')
            { skipped: true, reason: :error, error: e.message }
          end

          def extract_and_ingest_entities(text, person_name, knowledge_runner, reader_key:, token_hash:, sources:)
            return { success: false, count: 0 } unless entity_extractor_available?
            return { success: false, count: 0 } unless graph_projection_sources_current?(token_hash: token_hash, reader_key: reader_key, sources: sources)

            extractor = Object.new.extend(Legion::Extensions::Apollo::Runners::EntityExtractor)
            result = extractor.extract_entities(text: text[0, 4000])
            return { success: false, count: 0 } unless result.is_a?(Hash) && result[:success] == true && result[:entities]&.any?

            source_versions = sources.to_h { |entry| [entry[:source_path], entry[:version]] }
            lineage_tags = source_versions.flat_map { |path, version| ["source_path:#{path}", "source_version:#{path}=#{version}"] }
            count = 0

            result[:entities].each do |entity|
              claim = nil
              projection_status = 'unknown'
              break unless graph_projection_sources_current?(token_hash: token_hash, reader_key: reader_key, sources: sources)

              source_key = "entity:#{Digest::SHA256.hexdigest(json_dump([entity[:type], entity[:name], source_versions.sort]))}"
              claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(
                reader_key: reader_key, source_key: source_key, projection: 'apollo_entity'
              )
              next unless claim[:success] && claim[:claimed]
              next unless graph_projection_sources_current?(token_hash: token_hash, reader_key: reader_key, sources: sources)

              acknowledgment = knowledge_runner.handle_ingest(
                content:         "#{entity[:type]}: #{entity[:name]}",
                content_type:    entity[:type] == 'person' ? :association : :concept,
                tags:            ['teams', 'entity', "entity_type:#{entity[:type]}", "peer:#{person_name}", "reader:#{reader_key}"] + lineage_tags,
                source_agent:    'teams-entity-extractor',
                source_provider: 'microsoft',
                source_channel:  'teams_graph_api',
                access_scope:    'private',
                context:         { reader_key: reader_key, source_paths: source_versions.keys, source_versions: source_versions,
                                   entity_name: entity[:name], entity_type: entity[:type],
                                   confidence: entity[:confidence], extracted_from: person_name }
              )
              projection_status = graph_apollo_status(result: acknowledgment)
              count += 1 if projection_status == 'completed'
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: 'ApiIngest#ingest_entity')
            ensure
              if claim && claim[:claimed]
                Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(
                  reader_key: reader_key, source_key: source_key,
                  projection: 'apollo_entity', status: projection_status
                )
              end
            end

            { success: true, count: count }
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ApiIngest#extract_and_ingest_entities',
                             person_name: person_name)
            { success: false, count: 0 }
          end

          def apollo_available?
            defined?(Legion::Extensions::Apollo::Runners::Knowledge) &&
              defined?(Legion::Data::Model::ApolloEntry)
          end

          def entity_extractor_available?
            defined?(Legion::Extensions::Apollo::Runners::EntityExtractor) &&
              defined?(Legion::LLM) && Legion::LLM.respond_to?(:started?) && Legion::LLM.started?
          end

          def apollo_knowledge_runner
            @apollo_knowledge_runner ||= Object.new.extend(Legion::Extensions::Apollo::Runners::Knowledge)
          end

          def error_result(message)
            { result: { stored: 0, skipped: 0, error: message } }
          end
        end
      end
    end
  end
end
