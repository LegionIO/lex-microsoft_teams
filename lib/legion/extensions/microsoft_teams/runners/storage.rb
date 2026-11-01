# frozen_string_literal: true

require 'legion/extensions/microsoft_teams/helpers/store'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module Storage
          extend self
          extend Legion::Extensions::Definitions
          extend Legion::Extensions::MicrosoftTeams::Helpers::Store

          ARTIFACT_ROUTE_KINDS = {
            'transcripts' => 'transcript', 'recordings' => 'recording', 'segments' => 'call_segment', 'sessions' => 'call_session',
            'calls' => 'call', 'callRecords' => 'call', 'drives' => 'file', 'drive' => 'file', 'items' => 'file',
            'aiInsights' => 'meeting_insight', 'onlineMeetings' => 'meeting', 'people' => 'person',
            'joinedTeams' => 'team', 'teams' => 'team'
          }.freeze
          ARTIFACT_SOURCE_KINDS = { 'bot' => 'bot_activity', 'local' => 'local_record' }.freeze
          ARTIFACT_CHILD_COLLECTIONS = %w[sessions segments transcripts recordings].freeze

          %i[reader_context reader_context_by_key record_reader read_response record_response record_local_messages find_people
             find_conversations read_messages read_resources read_transcript_segments record_sync invalidate_reader
             claim_projection finish_projection authorized_sources source_message source_response].each do |method_name|
            definition method_name, mcp_exposed: false
          end

          def reader_context(token_hash:)
            store_database
            row = store_lookup(kind: :readers, key: :token_hash, value: token_hash)
            return {} unless row && store_time(value: row[:expires_at]) > Time.now

            row.slice(:reader_key, :tenant_id, :expires_at, :subject_id, :subject_kind, :identity_id, :principal_id)
          rescue StandardError => e
            store_failure(operation: :reader_context, exception: e)
            {}
          end

          def reader_context_by_key(reader_key:)
            store_database
            store_model(kind: :readers).where(reader_scope: store_reader_scope(reader_key: reader_key))
                                       .where { expires_at > Time.now }.order(Sequel.desc(:expires_at))
                                       .select(:reader_key, :tenant_id, :expires_at, :subject_id, :subject_kind, :identity_id, :principal_id)
                                       .naked.first || {}
          rescue StandardError => e
            store_failure(operation: :reader_context_by_key, exception: e)
            {}
          end

          def source_response(reader_key:, source_path:, body:)
            store_database
            path = store_resource_path(request_url: source_path)
            snapshots = store_model(kind: :responses).where(reader_scope: store_reader_scope(reader_key: reader_key), resource_path: path)
                                                     .where { expires_at > Time.now }.order(Sequel.desc(:observed_at), Sequel.desc(:id)).naked.all
            expected = store_string_keys(value: body)
            cursor_keys = %w[$skiptoken $skip skiptoken skip $deltatoken deltatoken].freeze
            snapshots.each do |snapshot|
              next unless store_decode(row: snapshot) == expected

              initial = snapshots.find do |row|
                row[:representation_key] == snapshot[:representation_key] &&
                  URI.decode_www_form(URI.parse(row[:request_url]).query.to_s).none? do |key, _|
                    cursor_keys.include?(key.downcase)
                  end
              end
              next unless initial && store_time(value: snapshot[:observed_at]) >= store_time(value: initial[:observed_at])

              return { success: true, source_path: path, version: Digest::SHA256.hexdigest(snapshot[:body_data]) }
            end
            { success: false, error: 'source_not_authorized' }
          rescue StandardError => e
            store_failure(operation: :source_response, exception: e)
          end

          def record_reader(token_hash:, reader_key:, expires_at:, tenant_id: nil, subject_id: nil, subject_kind: nil)
            database = store_database
            raise ArgumentError, 'Expected SHA256 token hash' unless token_hash.to_s.match?(/\A[0-9a-f]{64}\z/i)

            expiry = store_time(value: expires_at)
            return { success: false, error: 'expired_reader' } unless expiry && expiry > Time.now

            expiry = [expiry, Time.now + store_settings[:authorization_ttl]].min
            database.transaction(**(database.database_type == :sqlite ? { mode: :immediate } : {})) do
              person = if subject_kind.to_s == 'user' && subject_id
                         Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery.observe_person(
                           profile: { 'userId' => subject_id }, tenant_id: tenant_id, reader_key: reader_key
                         )
                       else
                         {}
                       end
              store_upsert(kind: :readers, key: :token_hash, value: token_hash,
                           attributes: { reader_key: reader_key, reader_scope: store_reader_scope(reader_key: reader_key),
                                         tenant_id: tenant_id, expires_at: expiry, observed_at: Time.now,
                                         subject_id: subject_id, subject_kind: subject_kind,
                                         identity_id: person[:identity_id], principal_id: person[:principal_id] })
            end
            { success: true }
          rescue StandardError => e
            store_failure(operation: :record_reader, exception: e)
          end

          def read_response(request_url:, reader_key:, representation_key: '')
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            key = store_digest(parts: [scope, store_request_identity(request_url: request_url), representation_key])
            row = store_lookup(kind: :responses, key: :snapshot_key, value: key)
            return { hit: false } unless row && store_time(value: row[:expires_at]) > Time.now

            { hit: true, status: row[:status], headers: store_string_keys(value: json_load(row[:headers_json])),
              body: store_decode(row: row) }
          rescue StandardError => e
            store_failure(operation: :read_response, exception: e)
            { hit: false }
          end

          def record_response(request_url:, method:, reader_key:, body:, status:, tenant_id: nil, headers: {}, **opts)
            return { success: false, error: 'upstream_response_failed' } unless (200..299).cover?(status.to_i)

            database = store_database
            scope = store_reader_scope(reader_key: reader_key)
            route = store_route(request_url: request_url)
            context = store_response_context(request_url: request_url, reader_key: reader_key, reader_scope: scope,
                                             tenant_id: tenant_id, headers: headers, route: route, options: opts)
            counts = Hash.new(0)
            database.transaction(**(database.database_type == :sqlite ? { mode: :immediate } : {})) do
              store_expire_resource(reader_scope: nil, resource_path: route[:conversation_path] || route[:path]) if method.to_s.upcase != 'GET'
              # A partial mutation response is not a replacement source representation.
              normalized_body = store_string_keys(value: body)
              store_capture_response(context: context, method: method, body: normalized_body, request_body: opts[:request_body], counts: counts)
              store_capture_snapshot(context: context, request_url: request_url, body: body, status: status,
                                     request_body: opts[:request_body], cacheable: method.to_s.upcase == 'GET' && !context[:capture][:stale])
              store_capture_coverage(context: context, request_url: request_url, body: normalized_body) if method.to_s.upcase == 'GET'
            end
            return { success: false, error: 'stale_source_response', counts: counts.to_h } if context[:capture][:stale]

            { success: true, counts: counts.to_h }
          rescue StandardError => e
            store_failure(operation: :record_response, exception: e)
          end

          def record_local_messages(messages:, reader_key:, tenant_id: nil)
            database = store_database
            scope = store_reader_scope(reader_key: reader_key)
            stored = 0
            database.transaction(**(database.database_type == :sqlite ? { mode: :immediate } : {})) do
              Array(messages).each do |entry|
                message = store_string_keys(value: entry.respond_to?(:to_h) ? entry.to_h : entry)
                external_id = message['message_id'] || message['client_msg_id'] || message['source_record_key']
                container = message['thread_id']
                raise ArgumentError, 'Local source identifier is required' if external_id.to_s.empty?

                if container.to_s.empty?
                  raw_context = { reader_key: reader_key, reader_scope: scope, tenant_id: tenant_id, source: 'local',
                                  representation_key: '', headers: {},
                                  route: { path: "/local/records/#{store_path_segment(value: external_id)}", parts: ['local', 'records', external_id] } }
                  store_capture_artifacts(context: raw_context, body: message, counts: Hash.new(0))
                  stored += 1
                  next
                end

                route = { path: "/local/chats/#{store_path_segment(value: container)}/messages",
                          conversation_path: "/local/chats/#{store_path_segment(value: container)}",
                          conversation_external_id: container, team_id: nil, kind: message['thread_type'],
                          reply_to_id: message['parent_message_id'] ||
                                       (message['reply_chain_id'] unless message['reply_chain_id'] == external_id) }
                context = { reader_key: reader_key, reader_scope: scope, tenant_id: tenant_id, source: 'local',
                            representation_key: '', route: route, headers: {} }
                conversation = store_capture_conversation(context: context,
                                                          profile: { 'id' => container, 'topic' => message['thread_topic'],
                                                                     'chatType' => message['thread_type'] })
                profile = { 'id' => external_id, 'body' => { 'content' => message['content'], 'contentType' => 'html' },
                            'createdDateTime' => message['compose_time'], 'lastModifiedDateTime' => message['edited_time'],
                            'deletedDateTime' => message['deleted_time'], 'replyToId' => route[:reply_to_id],
                            'from' => { 'user' => { 'id' => message['sender_id'], 'displayName' => message['sender'] } },
                            'deleted' => message['deleted'], 'etag' => message['source_sequence']&.to_s, 'localSource' => message }
                store_capture_message(context: context, conversation: conversation, profile: profile)
                stored += 1
              end
            end
            { success: true, stored: stored }
          rescue StandardError => e
            store_failure(operation: :record_local_messages, exception: e).merge(stored: 0)
          end

          def find_people(reader_key:, query:)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            accessible = store_observations(reader_scope: scope, entity_kind: 'conversation').select_map(:entity_id)
            participants = store_model(kind: :participants).where(reader_scope: scope, conversation_id: accessible)
                                                           .where { expires_at > Time.now }.naked.all
            people = store_matching_people(participants: participants, query: query)
            { people: people, complete: store_people_complete?(reader_scope: scope, conversation_ids: accessible) }
          rescue StandardError => e
            store_failure(operation: :find_people, exception: e).merge(people: [], complete: false)
          end

          def find_conversations(reader_key:, identity_id:, kind: nil)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            return { conversations: [] } if identity_id.nil?

            ids = store_model(kind: :participants).where(reader_scope: scope, identity_id: identity_id)
                                                  .where { expires_at > Time.now }.select_map(:conversation_id)
            conversations = store_observations(reader_scope: scope, entity_kind: 'conversation').where(entity_id: ids).all
                                                                                                .map { |row| store_payload(row: row) }
                                                                                                .select { |row| kind.nil? || row[:kind] == kind.to_s }
                                                                                                .uniq { |row| row[:id] }
            { conversations: conversations.map { |row| row.slice(:id, :external_id, :kind, :team_id, :topic, :resource_path) } }
          rescue StandardError => e
            store_failure(operation: :find_conversations, exception: e).merge(conversations: [])
          end

          def read_messages(reader_key:, conversation_id:, limit: 50, before: nil)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            observed = store_observations(reader_scope: scope, entity_kind: 'conversation', entity_id: conversation_id).first
            return { messages: [], coverage: { complete: false, stale: true, error: 'not_authorized' } } unless observed

            conversation = store_payload(row: observed)
            ids = store_model(kind: :messages).where(conversation_id: conversation_id, tombstoned: false).select_map(:id)
            rows = store_observations(reader_scope: scope, entity_kind: 'message').where(entity_id: ids).order(Sequel.desc(:observed_at)).all
                                                                                  .map { |row| store_payload(row: row) }.reject { |row| row[:tombstoned] }
                                                                                                                        .uniq { |row| row[:id] }
            coverage = store_message_coverage(reader_scope: scope, conversation: conversation, messages: rows)
            cutoff = store_time(value: before)
            rows.select! { |row| store_time(value: row[:created_at]) && store_time(value: row[:created_at]) < cutoff } if cutoff
            rows.sort_by! { |row| [store_time(value: row[:created_at]) || Time.at(0).utc, row[:external_id].to_s] }
            selected = rows.last(limit.to_i.clamp(1, store_settings[:max_messages]))
            { messages: store_message_ancestry(selected: selected, messages: rows), coverage: coverage }
          rescue StandardError => e
            store_failure(operation: :read_messages, exception: e).merge(messages: [], coverage: { complete: false, stale: true })
          end

          def read_resources(reader_key:, kind: nil, external_id: nil, parent_id: nil, conversation_id: nil, representation_key: nil)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            rows = store_observations(reader_scope: scope, entity_kind: 'artifact').order(Sequel.desc(:observed_at)).all
                                                                                   .map { |row| store_payload(row: row) }.uniq { |row| row[:id] }
            meetings = rows.select { |row| row[:kind] == 'meeting' && row[:conversation_id] }
            store_link_artifact_conversations(resources: rows, meetings: meetings)
            rows.select! { |row| kind.nil? || row[:kind] == kind.to_s }
            rows.select! { |row| external_id.nil? || row[:external_id] == external_id }
            rows.select! { |row| parent_id.nil? || row[:parent_id] == parent_id }
            rows.select! { |row| conversation_id.nil? || row[:conversation_id] == conversation_id }
            rows.select! { |row| representation_key.nil? || row[:representation_key] == representation_key }
            resources = rows.map do |row|
              row.slice(:id, :kind, :source_kind, :external_id, :parent_id, :conversation_id, :resource_path,
                        :representation_key, :content_type, :source_link, :modified_at, :observed_at)
                 .merge(body: store_decode(row: row))
            end
            coverage = store_resource_coverage(reader_scope: scope, resources: resources, meetings: meetings, conversation_id: conversation_id)
            { resources: resources, coverage: coverage }
          rescue StandardError => e
            store_failure(operation: :read_resources, exception: e).merge(resources: [], coverage: { complete: false, stale: true })
          end

          def read_transcript_segments(reader_key:, artifact_id:, representation_key: nil)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            dataset = store_observations(reader_scope: scope, entity_kind: 'artifact', entity_id: artifact_id)
            dataset = dataset.where(representation_key: representation_key) unless representation_key.nil?
            observed = dataset.first
            return { segments: [], resource: {}, error: 'not_authorized' } unless observed

            resource = store_payload(row: observed)
            return { segments: [], resource: {}, error: 'not_transcript' } unless resource[:kind] == 'transcript'

            content = store_decode(row: resource)
            segments = store_model(kind: :cues).where(artifact_id: artifact_id, reader_scope: scope).order(:ordinal).naked.all
            { segments:         segments.map { |row| row.slice(:ordinal, :start_ms, :end_ms, :speaker, :speaker_identity_id, :content, :raw_content) },
              resource:         resource.slice(:id, :external_id, :parent_id, :conversation_id, :representation_key, :content_type, :source_link),
              format_supported: content.is_a?(String) && content.valid_encoding? && content.lstrip.start_with?('WEBVTT') }
          rescue StandardError => e
            store_failure(operation: :read_transcript_segments, exception: e).merge(segments: [], resource: {})
          end

          def record_sync(reader_key:, resource_path:, complete:, next_link: nil, error: nil, resource_paths: nil)
            database = store_database
            scope = store_reader_scope(reader_key: reader_key)
            path = store_resource_path(request_url: resource_path)
            database.transaction(**(database.database_type == :sqlite ? { mode: :immediate } : {})) do
              evidence = store_sync_evidence(reader_scope: scope, resource_path: path, resource_paths: resource_paths, error: error)
              complete &&= error.nil? && next_link.nil? && evidence[:complete]
              store_upsert(kind: :coverage, key: :coverage_key, value: store_digest(parts: [scope, path]),
                           attributes: { reader_scope: scope, resource_path: path, complete: complete,
                                         next_link: next_link, error: error&.to_s, updated_at: Time.now,
                                         last_synced_at: evidence[:last_synced_at], expires_at: evidence[:expires_at] })
              store_reconcile_membership(reader_scope: scope, resource_path: path) if complete && %w[members allMembers].include?(path.split('/').last)
            end
            { success: true }
          rescue StandardError => e
            store_failure(operation: :record_sync, exception: e)
          end

          def invalidate_reader(reader_key:, resource_path: nil)
            database = store_database
            scope = store_reader_scope(reader_key: reader_key)
            database.transaction(**(database.database_type == :sqlite ? { mode: :immediate } : {})) do
              path = resource_path && store_resource_path(request_url: resource_path)
              store_expire_resource(reader_scope: scope, resource_path: path, revoke: true)
              store_model(kind: :readers).where(reader_scope: scope).delete unless path
            end
            { success: true }
          rescue StandardError => e
            store_failure(operation: :invalidate_reader, exception: e)
          end

          def authorized_sources(reader_key:, source_paths:)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            conversations = store_observations(reader_scope: scope, entity_kind: 'conversation').all
                                                                                                .to_h do |row|
              [
                row[:entity_id], store_payload(row: row)
              ]
            end
            live_ids = store_model(kind: :messages).where(tombstoned: false).select_map(:id)
            paths = store_observations(reader_scope: scope, entity_kind: 'message').where(entity_id: live_ids).all.filter_map do |row|
              message = store_payload(row: row)
              conversation = conversations[message[:conversation_id]]
              store_message_path(conversation: conversation, message: message) if conversation && !message[:tombstoned]
            end
            store_observations(reader_scope: scope, entity_kind: 'artifact').each do |row|
              paths << row[:resource_path]
              paths << store_payload(row: row)[:resource_path]
            end
            paths = paths.compact.uniq
            matches = Array(source_paths).each_with_object({}) do |input, result|
              canonical = store_resource_path(request_url: input)
              result[input] = canonical if paths.include?(canonical)
            end
            { authorized: matches.values.uniq, matches: matches }
          rescue StandardError => e
            store_failure(operation: :authorized_sources, exception: e).merge(authorized: [], matches: {})
          end

          def source_message(reader_key:, source_path:)
            store_database
            scope = store_reader_scope(reader_key: reader_key)
            path = store_resource_path(request_url: source_path)
            observations = store_observations(reader_scope: scope, entity_kind: 'message')
                           .where(resource_path: path).order(Sequel.desc(:observed_at))
            observations.each do |observation|
              message = store_payload(row: observation)
              source = store_model(kind: :messages)[message[:id]]
              next unless source && !source[:tombstoned] && !message[:tombstoned]
              next if store_stale_message?(previous: source.values, modified: store_time(value: message[:modified_at]),
                                           tombstoned: message[:tombstoned], revision: message[:revision])

              observed = store_observations(reader_scope: scope, entity_kind: 'conversation', entity_id: message[:conversation_id])
                         .order(Sequel.desc(:observed_at)).first
              next unless observed

              conversation = store_payload(row: observed)
              next unless store_message_path(conversation: conversation, message: message) == path

              raw = store_string_keys(value: message[:raw_payload])
              body = raw['body'].is_a?(Hash) ? raw['body']['content'] : raw['text']

              return { success: true, source_path: path, version: Digest::SHA256.hexdigest(message.fetch(:raw_json)),
                       conversation: conversation.slice(:id, :external_id, :kind, :source_kind, :resource_path),
                       message: message.merge(body: body, raw: raw, source_created_at: message[:created_at],
                                              source_modified_at: message[:modified_at], source_deleted_at: message[:deleted_at]) }
            end
            { success: false, error: 'source_not_authorized' }
          rescue StandardError => e
            store_failure(operation: :source_message, exception: e)
          end

          def claim_projection(reader_key:, source_key:, projection:)
            database = store_database
            key = store_digest(parts: [store_reader_scope(reader_key: reader_key), source_key, projection])
            database.transaction(savepoint: true, **(database.database_type == :sqlite ? { mode: :immediate } : {})) do
              Legion::Extensions::MicrosoftTeams::Data::Model::ProjectionClaim.create(
                claim_key: key, reader_scope: store_reader_scope(reader_key: reader_key),
                source_key: source_key, projection: projection, claimed_at: Time.now
              )
            end
            { success: true, claimed: true, status: 'claimed' }
          rescue Sequel::UniqueConstraintViolation => e
            log.debug("Teams source projection was already claimed: #{e.class}")
            row = Legion::Extensions::MicrosoftTeams::Data::Model::ProjectionClaim[claim_key: key]
            { success: true, claimed: false, status: row&.values&.fetch(:status) }
          rescue StandardError => e
            store_failure(operation: :claim_projection, exception: e).merge(claimed: false)
          end

          def finish_projection(reader_key:, source_key:, projection:, status:, error: nil)
            store_database
            return { success: false, error: 'invalid_projection_status' } unless %w[completed failed unknown].include?(status.to_s)

            key = store_digest(parts: [store_reader_scope(reader_key: reader_key), source_key, projection])
            updated = Legion::Extensions::MicrosoftTeams::Data::Model::ProjectionClaim
                      .where(claim_key: key, status: 'claimed')
                      .update(status: status.to_s, error: error&.to_s, finished_at: Time.now)
            { success: updated == 1 }
          rescue StandardError => e
            store_failure(operation: :finish_projection, exception: e)
          end

          private

          def store_response_context(request_url:, reader_key:, reader_scope:, tenant_id:, headers:, route:, options:)
            source = options.fetch(:source, :graph).to_s
            { reader_key: reader_key, reader_scope: reader_scope, tenant_id: tenant_id, source: source,
              source_namespace: source == 'bot' ? "bot:#{URI.parse(request_url).host}" : source,
              representation_key: options.fetch(:representation_key, ''), route: route, headers: store_string_keys(value: headers),
              capture: { stale: false } }
          end

          def store_capture_response(context:, method:, body:, request_body:, counts:)
            raise IOError, 'Graph returned an error payload' if context[:source] == 'graph' && body.is_a?(Hash) && body.key?('error')

            if context[:source] == 'bot'
              store_capture_bot(context: context, body: body, request_body: request_body, counts: counts)
            elsif method.to_s.upcase == 'DELETE'
              store_capture_delete(context: context, counts: counts)
            elsif method.to_s.upcase != 'PATCH'
              store_capture_graph(context: context, body: body, counts: counts)
            end
          end

          def store_matching_people(participants:, query:)
            query_tokens = query.to_s.downcase.scan(/[[:alnum:]@._+-]+/).sort
            people = participants.filter_map do |person|
              name_tokens = person[:display_name].to_s.downcase.scan(/[[:alnum:]]+/).sort
              email = person[:email].to_s.downcase
              next if query_tokens.empty? || (email != query.to_s.strip.downcase && !(query_tokens - name_tokens).empty?)

              person.slice(:identity_id, :principal_id, :display_name, :email, :external_id)
            end
            people.uniq { |person| person[:identity_id] || [person[:external_id], person[:email], person[:display_name]] }
          end

          def store_people_complete?(reader_scope:, conversation_ids:)
            chats = store_coverage(reader_scope: reader_scope, resource_path: '/conversations/directory/chats')
            channels = store_model(kind: :coverage)[coverage_key: store_digest(parts: [reader_scope, '/conversations/directory/channels'])]
            complete = chats[:complete] && !chats[:stale]
            if channels
              channel_coverage = store_coverage(reader_scope: reader_scope, resource_path: '/conversations/directory/channels')
              complete &&= channel_coverage[:complete] && !channel_coverage[:stale]
            end
            expired_participants = store_model(kind: :participants).where(reader_scope: reader_scope, conversation_id: conversation_ids)
                                                                   .where { expires_at <= Time.now }.any?
            complete && !expired_participants
          end

          def store_message_coverage(reader_scope:, conversation:, messages:)
            coverage = store_coverage(reader_scope: reader_scope, resource_path: "#{conversation[:resource_path]}/messages")
            return coverage unless conversation[:kind] == 'channel'

            replies = messages.reject { |row| row[:reply_to_id] }.map do |root|
              path = "#{store_message_path(conversation: conversation, message: root)}/replies"
              store_coverage(reader_scope: reader_scope, resource_path: path).merge(resource_path: path)
            end
            roots_complete = coverage[:complete] && !coverage[:stale]
            replies_complete = replies.all? { |entry| entry[:complete] && !entry[:stale] }
            coverage.merge(roots_complete: roots_complete, replies_complete: replies_complete, resources: replies,
                           complete: roots_complete && replies_complete,
                           stale: coverage[:stale] || replies.any? { |entry| entry[:stale] })
          end

          def store_message_ancestry(selected:, messages:)
            ancestors = []
            selected.each do |message|
              parent_id = message[:reply_to_id]
              visited = [message[:external_id]]
              while parent_id && !visited.include?(parent_id)
                parent = messages.find { |row| row[:external_id] == parent_id }
                break unless parent

                ancestors << parent.merge(context: true) unless selected.any? { |row| row[:id] == parent[:id] }
                visited << parent_id
                parent_id = parent[:reply_to_id]
              end
            end
            (selected + ancestors.uniq { |row| row[:id] }).sort_by do |row|
              [store_time(value: row[:created_at]) || Time.at(0).utc, row[:external_id].to_s]
            end
          end

          def store_link_artifact_conversations(resources:, meetings:)
            resources.each do |row|
              next if row[:conversation_id] || row[:parent_id].nil?

              parent_path = row[:resource_path].split(%r{/(?:transcripts|recordings|aiInsights)(?:/|\z)}, 2).first
              parent = meetings.find { |meeting| meeting[:external_id] == row[:parent_id] && meeting[:resource_path] == parent_path }
              row[:conversation_id] = parent[:conversation_id] if parent
            end
          end

          def store_resource_coverage(reader_scope:, resources:, meetings:, conversation_id:)
            paths = resources.filter_map do |row|
              "#{row[:resource_path].split('/transcripts', 2).first}/transcripts" if row[:kind] == 'transcript'
            end
            meetings.each do |meeting|
              next if conversation_id && meeting[:conversation_id] != conversation_id

              paths << "#{meeting[:resource_path]}/transcripts"
            end
            coverages = paths.uniq.map { |path| store_coverage(reader_scope: reader_scope, resource_path: path) }
            { complete: !coverages.empty? && coverages.all? { |value| value[:complete] && !value[:stale] },
              stale: coverages.empty? || coverages.any? { |value| value[:stale] }, resources: coverages }
          end

          def store_sync_evidence(reader_scope:, resource_path:, resource_paths:, error:)
            return { complete: false, expires_at: Time.now } if error

            if resource_path.start_with?('/conversations/directory/')
              return store_directory_evidence(reader_scope: reader_scope, resource_paths: resource_paths)
            end

            if store_model(kind: :responses).where(reader_scope: reader_scope, resource_path: resource_path).empty?
              raise IOError, 'No durably stored response for coverage'
            end

            store_response_evidence(reader_scope: reader_scope, resource_path: resource_path)
          end

          def store_directory_evidence(reader_scope:, resource_paths:)
            paths = Array(resource_paths).map { |value| store_resource_path(request_url: value) }.uniq
            dependencies = paths.map { |value| store_coverage(reader_scope: reader_scope, resource_path: value) }
            conversation_paths = paths.grep(%r{/(?:members|allMembers)\z}).map { |value| value.sub(%r{/(?:members|allMembers)\z}, '') }
            observations = store_observations(reader_scope: reader_scope, entity_kind: 'conversation').where(resource_path: conversation_paths).all
            participants = store_model(kind: :participants).where(reader_scope: reader_scope, conversation_id: observations.map { |row| row[:entity_id] })
            expiries = (dependencies + observations + participants.naked.all).filter_map { |row| store_time(value: row[:expires_at]) }
            expiry = expiries.min || Time.now
            { complete: !dependencies.empty? && dependencies.all? { |row| row[:complete] && !row[:stale] } && expiry > Time.now,
              expires_at: expiry, last_synced_at: dependencies.filter_map { |row| store_time(value: row[:last_synced_at]) }.min }
          end

          def store_upsert(kind:, key:, value:, attributes:)
            model = store_model(kind: kind)
            row = model[key => value]
            unless row
              begin
                return store_database.transaction(savepoint: true, **(store_database.database_type == :sqlite ? { mode: :immediate } : {})) do
                  model.create(attributes.merge(key => value)).values
                end
              rescue Sequel::UniqueConstraintViolation => e
                log.debug("Teams source upsert contended: #{e.class}")
                row = model[key => value]
                raise unless row
              end
            end
            row.lock!
            if kind == :messages
              return row.values if store_stale_message?(previous: row.values, modified: attributes[:modified_at],
                                                        tombstoned: attributes[:tombstoned], revision: attributes[:revision])
            elsif %i[conversations artifacts].include?(kind) && row[:modified_at]
              incoming = store_time(value: attributes[:modified_at])
              return row.values if incoming.nil? || incoming < store_time(value: row[:modified_at])
            end
            row.update(attributes)
            row.values
          end

          def store_capture_snapshot(context:, request_url:, body:, status:, request_body:, cacheable:)
            ttl = if context[:route][:parts]&.any? { |part| %w[members allMembers].include?(part) }
                    store_settings[:members_ttl]
                  elsif context[:route][:parts]&.any? { |part| %w[transcripts recordings content].include?(part) }
                    store_settings[:artifact_ttl]
                  else
                    store_settings[:response_ttl]
                  end
            ttl = [ttl, store_settings[:authorization_ttl]].min
            snapshot_key = store_digest(parts: [context[:reader_scope], store_request_identity(request_url: request_url), context[:representation_key]])
            store_upsert(kind: :responses, key: :snapshot_key,
                         value: snapshot_key,
                         attributes: store_encode(body: body).merge(
                           reader_scope: context[:reader_scope], resource_path: context[:route][:path], request_url: request_url,
                           representation_key: context[:representation_key], source_kind: context[:source], status: status.to_i,
                           headers_json: json_dump(context[:headers]), request_data: request_body && json_dump(request_body),
                           observed_at: Time.now, expires_at: Time.now + (cacheable ? ttl : 0)
                         ))
          end

          def store_capture_coverage(context:, request_url:, body:)
            next_link = body.is_a?(Hash) ? body['@odata.nextLink'] : nil
            query = URI.parse(request_url.to_s).query.to_s
            cursor = URI.decode_www_form(query).any? { |key, _| %w[$skiptoken $skip skiptoken skip].include?(key.downcase) }
            previous = store_model(kind: :coverage)[coverage_key: store_digest(parts: [context[:reader_scope], context[:route][:path]])]
            prior_link = previous && previous[:next_link]
            cursor ||= prior_link && store_request_identity(request_url: prior_link) == store_request_identity(request_url: request_url)
            filtered = URI.decode_www_form(query).any? { |key, _| %w[$filter $search].include?(key.downcase) }
            path = context[:route][:path]
            evidence = store_response_evidence(reader_scope: context[:reader_scope], resource_path: path)
            complete = next_link.nil? && !cursor && !filtered && evidence[:complete] && !context.dig(:capture, :stale)
            store_upsert(kind: :coverage, key: :coverage_key, value: store_digest(parts: [context[:reader_scope], path]),
                         attributes: { reader_scope: context[:reader_scope], resource_path: path,
                                       complete: complete, next_link: next_link, error: nil,
                                       last_synced_at: evidence[:last_synced_at], updated_at: Time.now,
                                       expires_at: context.dig(:capture, :stale) ? Time.now : evidence[:expires_at] })
            return unless complete && %w[members allMembers].include?(context[:route][:parts].last)

            store_reconcile_membership(reader_scope: context[:reader_scope], resource_path: path)
          end

          def store_reconcile_membership(reader_scope:, resource_path:)
            snapshots = store_model(kind: :responses).where(reader_scope: reader_scope, resource_path: resource_path)
                                                     .where { expires_at > Time.now }.naked.all
            initial_pages = snapshots.reject do |row|
              URI.decode_www_form(URI.parse(row[:request_url]).query.to_s).any? do |key, _|
                %w[$skiptoken $skip skiptoken skip $filter $search].include?(key.downcase)
              end
            end
            initial = initial_pages.max_by { |row| store_time(value: row[:observed_at]) }
            return unless initial

            profiles = []
            visited = []
            page = initial
            loop do
              return if visited.include?(page[:request_url])

              visited << page[:request_url]
              body = store_decode(row: page)
              return unless body.is_a?(Hash) && body['value'].is_a?(Array)

              profiles.concat(body['value'])
              next_link = body['@odata.nextLink']
              break unless next_link

              continuation = store_request_identity(request_url: next_link)
              page = snapshots.find { |row| store_request_identity(request_url: row[:request_url]) == continuation }
              return unless page
            end
            path = resource_path.sub(%r{/(?:members|allMembers)\z}, '')
            conversation_ids = store_observations(reader_scope: reader_scope, entity_kind: 'conversation')
                               .where(resource_path: path).select_map(:entity_id)
            ids = profiles.filter_map { |profile| profile['userId'] || profile['id'] }
            conversation_ids.each do |conversation_id|
              keys = ids.map { |id| store_digest(parts: [reader_scope, conversation_id, id]) }
              dataset = store_model(kind: :participants).where(reader_scope: reader_scope, conversation_id: conversation_id)
              dataset = dataset.exclude(source_key: keys) unless keys.empty?
              dataset.delete
            end
          end

          def store_expire_message_responses(conversation:)
            paths = store_model(kind: :responses).distinct.select_map(:resource_path).select do |path|
              route = store_route(request_url: path)
              route[:conversation_path] == conversation[:resource_path] ||
                (conversation[:kind] != 'channel' && route[:parts].last == 'chats')
            end
            store_model(kind: :responses).where(resource_path: paths).update(expires_at: Time.now)
            coverage = store_model(kind: :coverage)
            coverage.where(resource_path: paths).update(expires_at: Time.now)
          end

          def store_expire_resource(reader_scope:, resource_path:, revoke: false)
            %i[responses observations coverage].each do |kind|
              dataset = store_model(kind: kind).dataset
              dataset = dataset.where(reader_scope: reader_scope) if reader_scope
              rows = dataset.naked.all
              rows.each do |row|
                aggregate = kind == :coverage && row[:resource_path].start_with?('/conversations/directory/')
                next if resource_path && !aggregate && !(row[:resource_path] == resource_path ||
                                                        row[:resource_path].start_with?("#{resource_path}/") ||
                                                        resource_path.start_with?("#{row[:resource_path]}/"))

                store_model(kind: kind).where(id: row[:id]).update(expires_at: Time.now)
                store_cache_forget(key: "teams:store:responses:#{row[:snapshot_key]}") if kind == :responses
              end
            end
            return unless revoke

            conversations = store_model(kind: :conversations).naked.all.select do |row|
              resource_path.nil? || row[:resource_path] == resource_path || resource_path.start_with?("#{row[:resource_path]}/")
            end
            store_model(kind: :participants).where(reader_scope: reader_scope, conversation_id: conversations.map { |row| row[:id] })
                                            .update(expires_at: Time.now)
          end

          def store_observe(context:, kind:, row:, payload: row)
            key = store_digest(parts: [context[:reader_scope], kind, row[:id], context[:representation_key]])
            payload = payload.transform_values { |value| value.is_a?(Time) || value.is_a?(DateTime) ? value.iso8601(6) : value }
            store_upsert(kind: :observations, key: :observation_key, value: key,
                         attributes: { reader_scope: context[:reader_scope], source_kind: context[:source], entity_kind: kind,
                                       entity_id: row[:id], representation_key: context[:representation_key],
                                       resource_path: context[:route][:path], payload_json: json_dump(payload),
                                       observed_at: Time.now, expires_at: Time.now + store_settings[:authorization_ttl] })
          end

          def store_capture_graph(context:, body:, counts:)
            route = context[:route]
            parts = route[:parts]
            membership = parts.any? { |part| %w[members allMembers].include?(part) }
            if route[:conversation_path] && (parts.include?('messages') || membership)
              conversation = store_capture_conversation(context: context, profile: { 'id' => route[:conversation_external_id] })
              records = body.is_a?(Hash) && body.key?('value') ? Array(body['value']) : [body]
              records.each do |profile|
                next unless profile.is_a?(Hash)

                if membership
                  store_capture_participant(context: context, conversation: conversation, profile: profile)
                  counts[:participants] += 1
                elsif profile['id']
                  store_capture_message(context: context, conversation: conversation, profile: profile)
                  counts[:messages] += 1
                end
              end
            elsif parts.include?('chats') || (parts.include?('teams') &&
                  parts.any? { |part| %w[channels allChannels incomingChannels].include?(part) })
              records = body.is_a?(Hash) && body.key?('value') ? Array(body['value']) : [body]
              records.each do |profile|
                next unless profile.is_a?(Hash) && profile['id']

                store_capture_conversation(context: context, profile: profile)
                counts[:conversations] += 1
              end
            else
              store_capture_artifacts(context: context, body: body, counts: counts)
            end
          end

          def store_conversation_attributes(context:, profile:)
            route = context[:route]
            external_id = profile['id'] || route[:conversation_external_id]
            kind = profile['chatType'] || route[:kind]
            channel = kind == 'channel' || route[:team_id]
            team_id = profile['teamId'] || route[:team_id]
            path = route[:conversation_path] || if channel
                                                  "/teams/#{store_path_segment(value: team_id)}/channels/#{store_path_segment(value: external_id)}"
                                                else
                                                  "/chats/#{store_path_segment(value: external_id)}"
                                                end
            namespace = store_namespace(source: context[:source_namespace] || context[:source],
                                        tenant_id: context[:tenant_id], reader_key: context[:reader_key])
            key = store_digest(parts: [namespace, channel ? 'channel' : 'chat', team_id, external_id])
            previous = store_model(kind: :conversations)[source_key: key]&.values
            attributes = { source_key: key, source_kind: context[:source], tenant_id: context[:tenant_id], external_id: external_id,
                           team_id: team_id, kind: kind, topic: profile['topic'] || profile['displayName'], resource_path: path,
                           raw_json: json_dump(profile), modified_at: store_time(value: profile['lastUpdatedDateTime']),
                           observed_at: Time.now }
            attributes[:kind] ||= previous && previous[:kind]
            attributes[:topic] ||= previous && previous[:topic]
            attributes[:raw_json] = previous[:raw_json] if previous && profile.keys == ['id']
            attributes
          end

          def store_conversation_payload(context:, profile:, attributes:, row:)
            prior_payload = store_observed_payload(context: context, kind: 'conversation', entity_id: row[:id])
            payload = attributes.merge(id: row[:id], topic: profile['topic'] || profile['displayName'],
                                       raw_json: json_dump(profile))
            if prior_payload && (profile.keys == ['id'] ||
               (prior_payload[:modified_at] && (!attributes[:modified_at] ||
                attributes[:modified_at] < store_time(value: prior_payload[:modified_at]))))
              payload = prior_payload
            end
            payload
          end

          def store_capture_conversation(context:, profile:)
            attributes = store_conversation_attributes(context: context, profile: profile)
            row = store_upsert(kind: :conversations, key: :source_key, value: attributes[:source_key], attributes: attributes)
            payload = store_conversation_payload(context: context, profile: profile, attributes: attributes, row: row)
            route = context[:route].merge(path: attributes[:resource_path])
            store_observe(context: context.merge(route: route), kind: 'conversation', row: row, payload: payload)
            Array(profile['members']).each { |member| store_capture_participant(context: context, conversation: row, profile: member) }
            if profile['lastMessagePreview'].is_a?(Hash) && profile['lastMessagePreview']['id']
              store_capture_message(context: context, conversation: row, profile: profile['lastMessagePreview'])
            end
            row
          end

          def store_person(context:, profile:, member: false)
            oid = member ? profile['userId'] : profile['id']
            oid = nil unless context[:source] == 'graph'
            discovery = { 'userId' => oid, 'tenantId' => profile['tenantId'] || context[:tenant_id],
                          'displayName' => profile['displayName'] || profile['name'], 'mail' => profile['email'] || profile['mail'],
                          'userPrincipalName' => profile['userPrincipalName'] }
            person = Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery.observe_person(
              profile: discovery, tenant_id: context[:tenant_id], reader_key: context[:reader_key]
            )
            person.merge(display_name: person[:display_name] || profile['displayName'] || profile['name'],
                         email: person[:email] || profile['email'] || profile['mail'], external_id: person[:external_id] || oid)
          end

          def store_capture_participant(context:, conversation:, profile:)
            person = store_person(context: context, profile: profile, member: true)
            native_id = profile['userId'] || profile['id']
            return unless native_id

            key = store_digest(parts: [context[:reader_scope], conversation[:id], native_id])
            store_upsert(kind: :participants, key: :source_key, value: key,
                         attributes: person.slice(:identity_id, :principal_id, :external_id, :display_name, :email).merge(
                           reader_scope: context[:reader_scope], conversation_id: conversation[:id], raw_json: json_dump(profile),
                           observed_at: Time.now, expires_at: Time.now + store_settings[:authorization_ttl]
                         ))
          end

          def store_capture_message(context:, conversation:, profile:)
            external_id = profile['id']
            return unless external_id

            source = store_message_source(context: context, conversation: conversation, profile: profile)
            key = source.delete(:source_key)
            previous_model = store_model(kind: :messages)[source_key: key]
            previous_model&.lock!
            previous = previous_model&.values
            if store_message_stale?(context: context, previous: previous, source: source)
              context[:capture][:stale] = true if context[:capture]
              return previous
            end
            body = profile['body'] || { 'content' => profile['text'], 'contentType' => 'text' }
            attributes = store_message_attributes(context: context, conversation: conversation, profile: profile, source: source, body: body)
            source_path = store_message_path(conversation: conversation, message: attributes)
            attributes[:source_link] ||= context[:source] == 'graph' ? "https://graph.microsoft.com/v1.0#{source_path}" : source_path
            attributes = store_message_update_attributes(previous: previous, source: source, attributes: attributes, conversation: conversation)
            row = store_upsert(kind: :messages, key: :source_key, value: key, attributes: attributes)
            payload = attributes.merge(id: row[:id], source_id: external_id, plain_content: attributes[:body], raw_body: body, raw_payload: profile)
            store_observe(context: context.merge(route: context[:route].merge(path: source_path)),
                          kind: 'message', row: row, payload: payload)
            Array(profile['replies']).each do |reply|
              child_context = context.merge(route: context[:route].merge(reply_to_id: external_id))
              store_capture_message(context: child_context, conversation: conversation, profile: reply)
            end
            row
          end

          def store_message_update_attributes(previous:, source:, attributes:, conversation:)
            # Tombstone payloads usually contain only ID + deletion metadata.
            if previous && source[:tombstoned]
              attributes = previous.slice(:created_at, :sender_identity_id, :sender_external_id, :sender_name, :body, :body_type, :reply_to_id)
                                   .merge(attributes.reject { |field, value| value.nil? || (field == :body && value.empty?) })
            end
            if previous && (previous[:revision] != source[:revision] || store_time(value: previous[:modified_at]) != source[:modified_at] ||
                            previous[:tombstoned] != source[:tombstoned])
              store_expire_message_responses(conversation: conversation)
            end
            attributes
          end

          def store_message_source(context:, conversation:, profile:)
            reply_id = profile['replyToId'] || context[:route][:reply_to_id]
            recipient = profile.dig('recipient', 'id') || profile['targetedMessageRecipientId']
            key = store_digest(parts: [conversation[:source_key], conversation[:kind] == 'channel' ? reply_id : nil, profile['id'], recipient])
            modified = store_time(value: profile['lastModifiedDateTime'] || profile['lastEditedDateTime'] || profile['deletedDateTime'])
            deleted = store_time(value: profile['deletedDateTime'])
            { source_key: key, external_id: profile['id'], recipient_id: recipient, reply_to_id: reply_id,
              modified_at: modified || deleted, deleted_at: deleted,
              tombstoned: !deleted.nil? || profile.key?('@removed') || profile['deleted'] == true,
              revision: profile['etag'] || profile['@odata.etag'] }
          end

          def store_message_stale?(context:, previous:, source:)
            old_payload = previous && store_observed_payload(context: context, kind: 'message', entity_id: previous[:id])
            [previous, old_payload].compact.any? do |payload|
              store_stale_message?(previous: payload, modified: source[:modified_at], tombstoned: source[:tombstoned], revision: source[:revision])
            end
          end

          def store_message_attributes(context:, conversation:, profile:, source:, body:)
            sender = profile.dig('from', 'user') || profile['from'] || {}
            sender = {} unless sender.is_a?(Hash)
            person = store_person(context: context, profile: sender)
            source.merge(source_kind: context[:source], tenant_id: context[:tenant_id], conversation_id: conversation[:id],
                         sender_identity_id: person[:identity_id], sender_external_id: sender['id'], sender_name: person[:display_name],
                         body: store_plain_text(body: body), body_type: body.is_a?(Hash) ? body['contentType'] : 'text',
                         raw_json: json_dump(profile), source_link: profile['webUrl'],
                         created_at: store_time(value: profile['createdDateTime']), observed_at: Time.now)
          end

          def store_observed_payload(context:, kind:, entity_id:)
            key = store_digest(parts: [context[:reader_scope], kind, entity_id, context[:representation_key]])
            observation = store_model(kind: :observations)[observation_key: key]&.values
            observation && store_payload(row: observation)
          end

          def store_stale_message?(previous:, modified:, tombstoned:, revision:)
            if previous[:revision].to_s.match?(/\A\d+\z/) && revision.to_s.match?(/\A\d+\z/) &&
               revision.to_i != previous[:revision].to_i
              return revision.to_i < previous[:revision].to_i
            end

            previous_modified = store_time(value: previous[:modified_at])
            return true if previous_modified && modified && modified < previous_modified
            return true if previous_modified && !modified && !tombstoned
            return true if previous[:tombstoned] && !tombstoned && (!modified || !previous_modified || modified <= previous_modified)

            false
          end

          def store_capture_delete(context:, counts:)
            route = context[:route]
            return unless route[:conversation_path] && route[:message_id]

            conversation = store_capture_conversation(context: context, profile: { 'id' => route[:conversation_external_id] })
            store_capture_message(context: context, conversation: conversation,
                                  profile: { 'id' => route[:message_id], 'deletedDateTime' => Time.now.iso8601,
                                             'lastModifiedDateTime' => Time.now.iso8601 })
            counts[:messages] += 1
          end

          def store_capture_bot(context:, body:, request_body:, counts:)
            activity = store_string_keys(value: request_body || {})
            parts = context[:route][:parts]
            index = parts.index('conversations')
            container = activity.dig('conversation', 'id') || (index && parts[index + 1])
            message_id = body.is_a?(Hash) ? body['id'] : nil
            message_id ||= activity['id']
            if container && message_id
              route = context[:route].merge(conversation_path: "/bot/conversations/#{store_path_segment(value: container)}",
                                            conversation_external_id: container, reply_to_id: activity['replyToId'])
              bot_context = context.merge(route: route)
              conversation = store_capture_conversation(context: bot_context, profile: { 'id' => container })
              profile = activity.merge('id' => message_id, 'body' => { 'content' => activity['text'], 'contentType' => 'text' },
                                       'createdDateTime' => activity['timestamp'])
              store_capture_message(context: bot_context, conversation: conversation, profile: profile)
              counts[:messages] += 1
            end
            store_capture_artifacts(context: context, body: { 'response' => body, 'request' => activity }, counts: counts)
          end

          def store_capture_artifacts(context:, body:, counts:)
            collection = body.is_a?(Hash) && body.key?('value')
            records = collection ? Array(body['value']) : [body]
            kind = store_artifact_kind(context: context)
            records.each do |record|
              profile = record.is_a?(Hash) ? record : {}
              attributes = store_artifact_attributes(context: context, profile: profile, kind: kind, collection: collection)
              path = attributes[:resource_path]
              key = attributes.delete(:source_key)
              attributes.merge!(store_encode(body: record))
              row = store_upsert(kind: :artifacts, key: :source_key, value: key, attributes: attributes)
              payload = store_artifact_payload(context: context, attributes: attributes, row: row)
              store_observe(context: context, kind: 'artifact', row: row, payload: payload)
              if kind == 'transcript' && record.is_a?(String)
                store_capture_cues(artifact: row, content: store_decode(row: payload), reader_scope: context[:reader_scope])
              end
              store_person(context: context, profile: profile) if kind == 'profile'
              counts[:artifacts] += 1
              ARTIFACT_CHILD_COLLECTIONS.each do |child_collection|
                children = profile[child_collection]
                next unless children.is_a?(Array)

                child_route = store_route(request_url: "#{path}/#{child_collection}")
                store_capture_artifacts(context: context.merge(route: child_route), body: { 'value' => children }, counts: counts)
              end
            end
          end

          def store_artifact_kind(context:)
            parts = context[:route][:parts]
            kind = ARTIFACT_ROUTE_KINDS.find { |segment, _| parts.include?(segment) }&.last
            return kind if kind
            return 'profile' if parts == ['me'] || (parts.first == 'users' && parts.length == 2)

            ARTIFACT_SOURCE_KINDS.fetch(context[:source], 'resource')
          end

          def store_artifact_source(context:, profile:, kind:, collection:)
            route = context[:route]
            parts = route[:parts]
            path = route[:path]
            external_id = profile['id'] || (parts.last == 'content' ? parts[-2] : parts.last)
            # /me is a route alias, never a source user identifier.
            external_id = nil if external_id == 'me'
            path = "#{path}/#{store_path_segment(value: external_id)}" if collection && external_id
            path = "/users/#{store_path_segment(value: external_id)}" if kind == 'profile' && external_id
            namespace_reader = parts.first == 'me' && kind != 'profile' ? context[:reader_key] : nil
            namespace = store_namespace(source: context[:source_namespace] || context[:source],
                                        tenant_id: context[:tenant_id], reader_key: context[:reader_key])
            key = store_digest(parts: [namespace, namespace_reader, path, context[:representation_key]])
            parent_id = parts.include?('onlineMeetings') ? parts[parts.index('onlineMeetings') + 1] : parts[-2]
            conversation_id = store_artifact_conversation(context: context, profile: profile, kind: kind, parent_id: parent_id)
            { source_key: key, source_kind: context[:source], tenant_id: context[:tenant_id], kind: kind, external_id: external_id,
              parent_id: parent_id, conversation_id: conversation_id, resource_path: path, representation_key: context[:representation_key] }
          end

          def store_artifact_attributes(context:, profile:, kind:, collection:)
            source = store_artifact_source(context: context, profile: profile, kind: kind, collection: collection)
            source.merge(content_type: context[:headers].find { |header, _| header.downcase == 'content-type' }&.last,
                         source_link: profile['webUrl'] || profile['transcriptContentUrl'],
                         modified_at: store_time(value: profile['lastModifiedDateTime'] ||
                           context[:headers].find { |header, _| header.downcase == 'last-modified' }&.last), observed_at: Time.now)
          end

          def store_artifact_payload(context:, attributes:, row:)
            previous_payload = store_observed_payload(context: context, kind: 'artifact', entity_id: row[:id])
            if previous_payload && previous_payload[:modified_at] &&
               (!attributes[:modified_at] || attributes[:modified_at] < store_time(value: previous_payload[:modified_at]))
              return previous_payload
            end

            attributes.merge(id: row[:id])
          end

          def store_artifact_conversation(context:, profile:, kind:, parent_id:)
            thread_id = profile.dig('chatInfo', 'threadId')
            if kind == 'meeting' && thread_id
              route = { path: "/chats/#{store_path_segment(value: thread_id)}", conversation_path: "/chats/#{store_path_segment(value: thread_id)}",
                        conversation_external_id: thread_id, kind: 'meeting', team_id: nil }
              conversation = store_capture_conversation(context: context.merge(route: route),
                                                        profile: { 'id' => thread_id, 'chatType' => 'meeting' })
              return conversation[:id]
            end
            return nil unless parent_id

            parent_path = context[:route][:path].split(%r{/(?:transcripts|recordings|aiInsights)(?:/|\z)}, 2).first

            resources = store_observations(reader_scope: context[:reader_scope], entity_kind: 'artifact').all
                                                                                                         .map { |row| store_payload(row: row) }
            meeting = resources.find do |row|
              row[:kind] == 'meeting' && row[:external_id] == parent_id && row[:resource_path] == parent_path
            end
            meeting && meeting[:conversation_id]
          end

          def store_capture_cues(artifact:, content:, reader_scope:)
            store_model(kind: :cues).where(artifact_id: artifact[:id], reader_scope: reader_scope).delete
            return unless content.encoding.ascii_compatible? && content.valid_encoding? && content.lstrip.start_with?('WEBVTT')

            ordinal = 0
            content.split(/\r?\n\s*\r?\n/).each do |block|
              lines = block.lines.map(&:chomp)
              timing_index = lines.index { |line| line.include?('-->') }
              next unless timing_index

              timing = lines[timing_index].match(/(?:(\d+):)?(\d{2}):(\d{2})\.(\d{3})\s+-->\s+(?:(\d+):)?(\d{2}):(\d{2})\.(\d{3})/)
              next unless timing

              start_ms = (((((timing[1].to_i * 60) + timing[2].to_i) * 60) + timing[3].to_i) * 1000) + timing[4].to_i
              end_ms = (((((timing[5].to_i * 60) + timing[6].to_i) * 60) + timing[7].to_i) * 1000) + timing[8].to_i
              raw = lines[(timing_index + 1)..].join("\n")
              speaker = raw[/<v(?:\.[^\s>]*)?\s+([^>]+)>/, 1]
              store_model(kind: :cues).create(artifact_id: artifact[:id], reader_scope: reader_scope, ordinal: ordinal,
                                              start_ms: start_ms, end_ms: end_ms, speaker: speaker, speaker_identity_id: nil,
                                              content: store_plain_text(body: raw), raw_content: raw)
              ordinal += 1
            end
          end
        end
      end
    end
  end
end
