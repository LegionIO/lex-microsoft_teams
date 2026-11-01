# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class ReaderContext < Sequel::Model(Legion::Data::Connection.sequel[:teams_reader_contexts])
          end
        end
      end
    end
  end
end
