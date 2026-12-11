# @spec RAILS-CONTROL-PLANE-043
class AddScannerClosedAtToPgHeroOverviewRepairs < ActiveRecord::Migration[8.1]
  def change
    add_column :pg_hero_overview_repairs, :scanner_closed_at, :datetime,
      comment: "When this scanner last closed the managed GitHub issue."
  end
end
