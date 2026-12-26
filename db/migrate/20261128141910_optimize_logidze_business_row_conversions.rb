# frozen_string_literal: true

class OptimizeLogidzeBusinessRowConversions < ActiveRecord::Migration[8.1]
  def up
    # CREATE OR REPLACE retains the dependent audit triggers.
    create_function :logidze_logger, version: 6
  end

  def down
    create_function :logidze_logger, version: 5
  end
end
