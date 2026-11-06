# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Helpers
        module Identities
          private

          def identity_reader_matches_process?(reader:)
            return false unless defined?(Legion::Identity::Process)

            expiry = reader[:expires_at]
            reader[:principal_id] && expiry.respond_to?(:to_time) && expiry.to_time > Time.now &&
              Legion::Identity::Process.db_principal_id == reader[:principal_id]
          end

          def identity_subject(profile:, tenant_id:)
            tenant = tenant_id.to_s.downcase
            type = (profile[:'@odata.type'] || profile['@odata.type']).to_s.downcase
            object_id = profile[:userId] || profile['userId'] || profile[:user_id] || profile['user_id']
            object_id ||= profile[:id] || profile['id'] unless type.include?('conversationmember') || type.end_with?('.person')
            object_id = object_id.to_s.downcase
            guid = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
            return nil unless guid.match?(tenant) && guid.match?(object_id)

            profile_tenant = profile[:tenantId] || profile['tenantId'] || profile[:tenant_id] || profile['tenant_id']
            return nil if profile_tenant && profile_tenant.to_s.downcase != tenant

            { key: "#{tenant}:#{object_id}", object_id: object_id }
          end

          def identity_linked_record(provider_id:, key:)
            identities = Legion::Data::Model::Identity::Identity.where(provider_id: provider_id, provider_identity_key: key).all
            return { conflict: true } if identities.map(&:principal_id).uniq.size > 1

            identities.first&.values
          end
        end
      end
    end
  end
end
