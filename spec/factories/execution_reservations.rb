# frozen_string_literal: true

FactoryBot.define do
  factory :execution_reservation do
    association :review_dependency_build, status: "pending_admission"
    account { review_dependency_build.account }
    project { review_dependency_build.project }
    user { review_dependency_build.user }
    kind { "review_dependency_image" }
    capacity_class { "background" }
    profile_name { "review_dependency_image" }
    profile_version { 1 }
    generation { 1 }
    priority { 0 }
    container_host { review_dependency_build.container_host }
    source_identity { review_dependency_build.dependency_key }
    sequence(:idempotency_key) { |number| "image-request:#{number}" }
    cpu_quota { 100_000 }
    memory_bytes { 3.gigabytes }
    disk_bytes { 3.gigabytes }
    concurrency_units { 1 }
    pids_limit { 128 }
    execution_timeout_seconds { 2700 }
    requested_at { Time.current }
    request_expires_at { requested_at + 1.hour }
  end
end
