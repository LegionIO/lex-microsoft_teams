# frozen_string_literal: true

require 'digest'
require 'legion/extensions/microsoft_teams/helpers/identities'

module Legion
  module Extensions
    module MicrosoftTeams
      module Absorbers
        class Chat < Legion::Extensions::Absorbers::Base
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities

          pattern :url, 'teams.microsoft.com/l/chat/19:*@*'
          pattern :url, 'teams.microsoft.com/l/chat/19:*_*@*'
          description 'Absorbs a Teams chat thread (messages, replies, participants) into Apollo'

          def absorb(url: nil, context: {}, **)
            @source_token = context[:token] || Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
            chat_id = extract_chat_id(url)
            return { success: false, error: 'could not extract chat id from url' } unless chat_id

            chat = chats_runner.get_chat(chat_id: chat_id, token: @source_token, refresh: true)[:result]
            @source_context = Legion::Extensions::MicrosoftTeams::Runners::Storage.reader_context(token_hash: Digest::SHA256.hexdigest(@source_token.to_s))
            results = { chat_id: chat_id, chunks: 0, skipped: 0, errors: [] }
            results[:errors] << 'chat_metadata_unavailable' unless chat.is_a?(Hash) && !chat['error'] && !chat[:error]
            results[:errors] << 'source_reader_unauthorized' unless identity_reader_matches_process?(reader: @source_context)
            path = "/chats/#{URI.encode_uri_component(chat_id)}"

            ingest_messages(chat_id: chat_id, path: path, results: results)
            ingest_members(chat_id: chat_id, path: path, results: results)
            results.merge(success: results[:errors].empty?, partial: results[:errors].any?)
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'Chat#absorb', url: url)
            { success: false, partial: true, error: e.message }
          end

          private

          def chats_runner
            @chats_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Chats)
          end

          def messages_runner
            @messages_runner ||= Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Messages)
          end

          def extract_chat_id(url)
            return unless url.is_a?(String)

            match = url.match(%r{/l/chat/(19:[^/?#]+)})
            URI.decode_uri_component(match[1]) if match
          end

          def ingest_messages(chat_id:, path:, results:)
            response = messages_runner.list_chat_messages(chat_id: chat_id, top: 50, token: @source_token, refresh: true)
            body = response.is_a?(Hash) ? response[:result] : nil
            unless body.is_a?(Hash) && body['value'].is_a?(Array) && !body['error']
              results[:errors] << 'messages_unavailable'
              return
            end
            results[:errors] << 'messages_incomplete' if body['@odata.nextLink']
            sources = []
            body['value'].reverse_each do |message|
              next if message['deletedDateTime']

              message_id = message['id']
              unless message_id && !message_id.empty?
                results[:errors] << 'message_id_unavailable'
                next
              end
              source_path = "#{path}/messages/#{URI.encode_uri_component(message_id)}"
              sources << { source_path: source_path, body: message }
              replies = messages_runner.list_message_replies(chat_id: chat_id, message_id: message_id, top: 50,
                                                             token: @source_token, refresh: true)[:result]
              unless replies.is_a?(Hash) && replies['value'].is_a?(Array) && !replies['error']
                results[:errors] << 'replies_unavailable'
                next
              end
              results[:errors] << 'replies_incomplete' if replies['@odata.nextLink']
              replies['value'].each do |reply|
                next if reply['deletedDateTime']

                sources << { source_path: "#{path}/messages/#{URI.encode_uri_component(reply['id'].to_s)}", body: reply }
              end
            end
            return if sources.empty?

            project_sources(sources: sources, members: false, results: results, content_type: 'teams_chat_thread')
          rescue StandardError => e
            results[:errors] << 'messages_failed'
            handle_exception(e, level: :warn, operation: 'Chat#ingest_messages', chat_id: chat_id)
          end

          def ingest_members(chat_id:, path:, results:)
            response = chats_runner.list_chat_members(chat_id: chat_id, token: @source_token, refresh: true)
            body = response.is_a?(Hash) ? response[:result] : nil
            unless body.is_a?(Hash) && body['value'].is_a?(Array) && !body['error']
              results[:errors] << 'members_unavailable'
              return
            end
            results[:errors] << 'members_incomplete' if body['@odata.nextLink']
            return if body['value'].empty?

            project_sources(sources: [{ source_path: "#{path}/members", body: body }], members: true,
                            results: results, content_type: 'teams_chat_participants')
          rescue StandardError => e
            results[:errors] << 'members_failed'
            handle_exception(e, level: :warn, operation: 'Chat#ingest_members', chat_id: chat_id)
          end

          def project_sources(sources:, members:, results:, content_type:)
            proof = chat_source_evidence(sources: sources, members: members, results: results)
            return unless proof

            claim_key = { reader_key: proof[:reader][:reader_key],
                          source_key: Digest::SHA256.hexdigest(json_dump(proof[:versions].sort)),
                          projection: "chat_absorption:#{content_type}" }
            return unless chat_claim_projection(claim_key: claim_key, results: results)

            # The durable claim stays consumed even if Apollo raises after publishing.
            status = 'unknown'
            error = nil
            begin
              current = chat_source_evidence(sources: sources, members: members, results: results)
              unless current && current[:evidence] == proof[:evidence] && current[:reader].except(:expires_at) == proof[:reader].except(:expires_at)
                status = 'failed'
                results[:errors] << 'source_changed_or_unauthorized'
                return
              end

              outcome = chat_publish_sources(proof: current, members: members, content_type: content_type)
              completed = outcome.is_a?(Hash) && outcome[:success] == true
              status = completed ? 'completed' : 'unknown'
              status = 'failed' if outcome.is_a?(Hash) && outcome[:success] == false
            rescue StandardError => e
              error = e.class.name
              raise
            ensure
              chat_finish_projection(claim_key: claim_key, status: status, results: results, error: error)
            end
            completed ? results[:chunks] += 1 : results[:errors] << 'projection_failed_or_uncertain'
          rescue StandardError => e
            results[:errors] << 'projection_failed_or_uncertain'
            handle_exception(e, level: :warn, operation: 'Chat#project_sources')
          end

          def chat_source_evidence(sources:, members:, results:)
            storage = Legion::Extensions::MicrosoftTeams::Runners::Storage
            reader = storage.reader_context(token_hash: Digest::SHA256.hexdigest(@source_token.to_s))
            unless reader[:reader_key] == @source_context[:reader_key] && identity_reader_matches_process?(reader: reader)
              results[:errors] << 'source_reader_unauthorized'
              return
            end

            evidence = sources.map { |source| chat_source_proof(source: source, members: members, reader_key: reader[:reader_key]) }
            if evidence.any?(&:nil?)
              results[:errors] << 'source_evidence_unavailable'
              return
            end

            { reader: reader, evidence: evidence, versions: evidence.to_h { |source| [source[:source_path], source[:version]] } }
          end

          def chat_source_proof(source:, members:, reader_key:)
            storage = Legion::Extensions::MicrosoftTeams::Runners::Storage
            if members
              snapshot = storage.source_response(reader_key: reader_key, source_path: source[:source_path], body: source[:body])
              return unless snapshot[:success]

              source.merge(source_path: snapshot[:source_path], version: snapshot[:version])
            else
              persisted = storage.source_message(reader_key: reader_key, source_path: source[:source_path])
              return unless persisted[:success] && persisted.dig(:conversation, :source_kind) == 'graph' &&
                            persisted.dig(:message, :raw) == source[:body]

              { source_path: persisted[:source_path], version: persisted[:version], body: persisted.dig(:message, :raw) }
            end
          end

          def chat_claim_projection(claim_key:, results:)
            claim = Legion::Extensions::MicrosoftTeams::Runners::Storage.claim_projection(**claim_key)
            return true if claim[:success] && claim[:claimed]

            if claim[:success] && claim[:status] == 'completed'
              results[:skipped] += 1
            else
              results[:errors] << 'projection_unavailable_or_uncertain'
            end
            false
          end

          def chat_publish_sources(proof:, members:, content_type:)
            reader = proof[:reader]
            versions = proof[:versions]
            paths = proof[:evidence].map { |source| source[:source_path] }
            payload = { content: json_dump(proof[:evidence].map { |source| source[:body] }),
                        tags: ['teams', 'chat', "reader:#{reader[:reader_key]}"] + paths.map { |path| "source_path:#{path}" } +
                              versions.map { |path, version| "source_version:#{path}=#{version}" },
                        content_type: content_type, access_scope: 'private', scope: :local,
                        metadata: reader.merge(source_paths: paths, source_versions: versions) }
            if members
              absorb_raw(**payload)
            else
              absorb_to_knowledge(**payload, source_file: paths.first, heading: 'Teams chat messages')
            end
          end

          def chat_finish_projection(claim_key:, status:, results:, error:)
            finished = Legion::Extensions::MicrosoftTeams::Runners::Storage.finish_projection(**claim_key, status: status, error: error)
            results[:errors] << 'projection_status_unavailable' unless finished[:success]
          end
        end
      end
    end
  end
end
