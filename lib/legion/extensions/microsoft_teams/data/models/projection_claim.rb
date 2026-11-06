# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class ProjectionClaim < Sequel::Model(Legion::Data::Connection.sequel[:teams_projection_claims])
          end
        end
      end
    end
  end
end
