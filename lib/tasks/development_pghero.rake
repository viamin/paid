# frozen_string_literal: true

# Manual verification entry point for the development PgHero Overview scan.
# Performs the scheduled job so both paths share the collector, policy,
# persisted state, and issue filer.
#
# @spec RAILS-CONTROL-PLANE-026
namespace :development do
  desc "Scan the development PgHero Overview and file/update self-repo issues (same path as the scheduled job)"
  task pg_hero_overview_scan: :environment do
    PgHeroOverviewScanJob.perform_now
  end
  desc "Preview repair assessment without GitHub writes or committed scanner state"
  task pg_hero_overview_preview: :environment do
    results = PgHeroOverviewScanJob.perform_now(dry_run: true)
    puts JSON.pretty_generate(Array(results).map(&:to_h))
  end

  # Explicit repair acceptance recording: the manual decision path a pending
  # requirement waits on; issue closure never implies acceptance.
  # @spec RAILS-CONTROL-PLANE-043
  desc "Record explicit acceptance evidence for a development PgHero repair issue. " \
    "Optional PROJECT_ID selects one self repo when several own the same issue number."
  task :pg_hero_repair_acceptance, [ :issue_number, :kind, :reference ] => :environment do |_task, args|
    TenantContext.with_system_access do
      number = Integer(args.fetch(:issue_number))
      scope = PgHeroOverviewRepair.where(github_issue_number: number)
      scope = scope.where(project_id: Integer(ENV.fetch("PROJECT_ID"))) if ENV["PROJECT_ID"].present?
      repairs = scope.to_a
      abort "No development PgHero repair owns issue ##{number}." if repairs.empty?
      if repairs.many?
        owners = repairs.map { |repair| "project #{repair.project_id} (#{repair.project.full_name})" }.join(", ")
        abort "Issue ##{number} maps to repairs in several self repos (#{owners}); retry with PROJECT_ID."
      end

      repairs.first.record_acceptance!(kind: args.fetch(:kind), reference: args.fetch(:reference))
      puts "Recorded #{args.fetch(:kind)} acceptance (#{args.fetch(:reference)}) for repair issue ##{number}."
    end
  rescue ArgumentError, KeyError, TypeError, ActiveRecord::RecordInvalid
    abort %(Usage: bin/rails 'development:pg_hero_repair_acceptance[<issue-number>,<kind>,<reference>]' [PROJECT_ID=<id>])
  end
end
