class CreatePullRequestImplementationLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :pull_request_implementation_links do |t|
      t.references :pull_request, null: false, foreign_key: { to_table: :issues }
      t.references :issue, null: false, foreign_key: true
      t.string :evidence, null: false

      t.timestamps
    end

    add_index :pull_request_implementation_links, [ :pull_request_id, :issue_id ], unique: true,
      name: "index_pr_implementation_links_on_pr_and_issue"
  end
end
