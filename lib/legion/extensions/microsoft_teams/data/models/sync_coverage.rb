# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SyncCoverage < Sequel::Model(Legion::Data::Connection.sequel[:teams_sync_coverage])
          end
        end
      end
    end
  end
end
