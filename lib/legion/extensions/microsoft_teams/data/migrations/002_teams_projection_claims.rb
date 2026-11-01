# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:teams_projection_claims) do
      primary_key :id
      String :claim_key, size: 64, null: false, unique: true
      String :reader_scope, size: 64, null: false
      String :source_key, text: true, null: false
      String :projection, null: false
      DateTime :claimed_at, null: false
      String :status, null: false, default: 'claimed'
      String :error, text: true
      DateTime :finished_at
      index :reader_scope
    end
  end
end
