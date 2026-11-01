# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:teams_reader_contexts) do
      primary_key :id
      String :token_hash, size: 64, null: false, unique: true
      String :reader_key, text: true, null: false
      String :reader_scope, size: 64, null: false
      String :tenant_id
      String :subject_id
      String :subject_kind
      Integer :identity_id
      Integer :principal_id
      DateTime :expires_at, null: false
      DateTime :observed_at, null: false
      index :reader_scope
    end

    create_table(:teams_source_responses) do
      primary_key :id
      String :snapshot_key, size: 64, null: false, unique: true
      String :reader_scope, size: 64, null: false
      String :resource_path, text: true, null: false
      String :request_url, text: true, null: false
      String :representation_key, text: true, null: false
      String :source_kind, null: false
      Integer :status, null: false
      String :headers_json, text: true, null: false
      String :body_data, text: true, null: false
      String :body_encoding, null: false
      String :request_data, text: true
      DateTime :observed_at, null: false
      DateTime :expires_at, null: false
      index :reader_scope
    end

    create_table(:teams_source_conversations) do
      primary_key :id
      String :source_key, size: 64, null: false, unique: true
      String :source_kind, null: false
      String :tenant_id
      String :external_id, text: true, null: false
      String :team_id
      String :kind
      String :topic, text: true
      String :resource_path, text: true, null: false
      String :raw_json, text: true, null: false
      DateTime :modified_at
      DateTime :observed_at, null: false
    end

    create_table(:teams_source_participants) do
      primary_key :id
      String :source_key, size: 64, null: false, unique: true
      String :reader_scope, size: 64, null: false
      foreign_key :conversation_id, :teams_source_conversations, null: false
      Integer :identity_id
      Integer :principal_id
      String :external_id
      String :display_name, text: true
      String :email, text: true
      String :raw_json, text: true, null: false
      DateTime :observed_at, null: false
      DateTime :expires_at, null: false
      index %i[reader_scope identity_id]
      index :conversation_id
    end

    create_table(:teams_source_messages) do
      primary_key :id
      String :source_key, size: 64, null: false, unique: true
      String :source_kind, null: false
      String :tenant_id
      foreign_key :conversation_id, :teams_source_conversations, null: false
      String :external_id, text: true, null: false
      String :recipient_id, text: true
      String :reply_to_id, text: true
      Integer :sender_identity_id
      String :sender_external_id
      String :sender_name, text: true
      String :body, text: true
      String :body_type
      String :raw_json, text: true, null: false
      String :source_link, text: true
      String :revision
      DateTime :created_at
      DateTime :modified_at
      DateTime :deleted_at
      TrueClass :tombstoned, null: false, default: false
      DateTime :observed_at, null: false
      index %i[conversation_id created_at]
      index :sender_identity_id
    end

    create_table(:teams_source_artifacts) do
      primary_key :id
      String :source_key, size: 64, null: false, unique: true
      String :source_kind, null: false
      String :tenant_id
      String :kind, null: false
      String :external_id, text: true
      String :parent_id, text: true
      foreign_key :conversation_id, :teams_source_conversations
      String :resource_path, text: true, null: false
      String :representation_key, text: true, null: false
      String :content_type
      String :body_data, text: true, null: false
      String :body_encoding, null: false
      String :source_link, text: true
      DateTime :modified_at
      DateTime :observed_at, null: false
      index :kind
    end

    create_table(:teams_transcript_cues) do
      primary_key :id
      foreign_key :artifact_id, :teams_source_artifacts, null: false
      String :reader_scope, size: 64, null: false
      Integer :ordinal, null: false
      Integer :start_ms, null: false
      Integer :end_ms, null: false
      String :speaker, text: true
      Integer :speaker_identity_id
      String :content, text: true, null: false
      String :raw_content, text: true, null: false
      index %i[artifact_id reader_scope ordinal], unique: true
    end

    create_table(:teams_source_observations) do
      primary_key :id
      String :observation_key, size: 64, null: false, unique: true
      String :reader_scope, size: 64, null: false
      String :source_kind, null: false
      String :entity_kind, null: false
      Integer :entity_id, null: false
      String :representation_key, text: true, null: false
      String :resource_path, text: true, null: false
      String :payload_json, text: true, null: false
      DateTime :observed_at, null: false
      DateTime :expires_at, null: false
      index %i[reader_scope entity_kind entity_id]
    end

    create_table(:teams_sync_coverage) do
      primary_key :id
      String :coverage_key, size: 64, null: false, unique: true
      String :reader_scope, size: 64, null: false
      String :resource_path, text: true, null: false
      TrueClass :complete, null: false, default: false
      String :next_link, text: true
      String :error, text: true
      DateTime :last_synced_at
      DateTime :expires_at
      DateTime :updated_at, null: false
      index :reader_scope
    end
  end
end
