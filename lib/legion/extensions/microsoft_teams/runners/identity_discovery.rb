# frozen_string_literal: true

require_relative '../helpers/identities'
require 'legion/data/helper'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module IdentityDiscovery
          extend self

          extend Legion::Extensions::Definitions
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::MicrosoftTeams::Helpers::Identities
          include Legion::Data::Helper
          include Legion::Logging::Helper

          def observe_person(profile:, tenant_id:, reader_key:)
            person = identity_observed_attributes(profile: profile)
            subject = identity_subject(profile: profile, tenant_id: tenant_id)
            return person.merge(unresolved: :unknown_subject) unless subject && !reader_key.to_s.empty?

            person[:external_id] = subject[:object_id]
            unless defined?(Legion::Data::Model::Identity::Identity) && Legion::Data.respond_to?(:connected?) && Legion::Data.connected?
              return person.merge(unresolved: :identity_store_unavailable)
            end

            database = data_connection
            sqlite = database.database_type == :sqlite
            transaction_options = { savepoint: true }
            transaction_options[:mode] = :immediate if sqlite

            attempts = 0
            begin
              database.transaction(**transaction_options) do
                provider = Legion::Data::Model::Identity::Provider[name: 'entra_delegated'] ||
                           Legion::Data::Model::Identity::Provider.create(name: 'entra_delegated', provider_type: 'authenticate',
                                                                          facing: 'both', source: 'teams_discovery', enabled: true)
                # SQLite owns the writer lock before any reads; other databases lock the provider.
                # Explicit multi-principal links remain ambiguous rather than being merged.
                provider = Legion::Data::Model::Identity::Provider.where(id: provider.id).for_update.first
                return person.merge(unresolved: :disabled_provider) unless provider[:enabled]

                identity = identity_linked_record(provider_id: provider.id, key: subject[:key])
                return person.merge(unresolved: :conflicting_principals) if identity && identity[:conflict]

                if identity
                  return person.merge(unresolved: :inactive_identity) unless identity[:active]

                  principal = Legion::Data::Model::Identity::Principal[identity[:principal_id]]
                  return person.merge(unresolved: :inactive_principal) unless principal && principal[:active]
                else
                  principal = Legion::Data::Model::Identity::Principal[canonical_name: "entra:#{subject[:key]}", kind: 'human'] ||
                              Legion::Data::Model::Identity::Principal.create(canonical_name: "entra:#{subject[:key]}", kind: 'human',
                                                                              display_name: person[:display_name], active: true)
                  return person.merge(unresolved: :inactive_principal) unless principal[:active]

                  identity = Legion::Data::Model::Identity::Identity.create(principal_id: principal.id, provider_id: provider.id,
                                                                            provider_identity_key: subject[:key], active: true).values
                end
                person.merge(identity_id: identity[:id], principal_id: principal.id)
              end
            rescue Sequel::UniqueConstraintViolation => e
              attempts += 1
              log.debug("Teams identity discovery contended: #{e.class}")
              retry unless sqlite || attempts >= 3

              raise
            end
          end

          definition :observe_person, mcp_exposed: false

          private

          def identity_observed_attributes(profile:)
            {
              identity_id: nil, principal_id: nil,
              display_name: profile[:displayName] || profile['displayName'] || profile[:display_name] || profile['display_name'],
              email: profile[:mail] || profile['mail'] || profile[:email] || profile['email'] ||
                profile[:userPrincipalName] || profile['userPrincipalName'],
              external_id: nil
            }
          end
        end
      end
    end
  end
end
