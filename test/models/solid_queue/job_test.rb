require "test_helper"

class SolidQueue::JobTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  class NonOverlappingJob < ApplicationJob
    limits_concurrency key: ->(job_result, **) { job_result }

    def perform(job_result)
    end
  end

  class DiscardableNonOverlappingJob < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, on_conflict: :discard
  end

  class BoundedBlockedJob < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, on_conflict: :block, max_blocked: 1
  end

  class BoundedBlockedThrottledJob < NonOverlappingJob
    limits_concurrency to: 2, key: ->(job_result, **) { job_result }, on_conflict: :block, max_blocked: 2
  end

  class BoundedBlockedOddKeyJob < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { "?key :name #{job_result.id}" }, on_conflict: :block, max_blocked: 1
  end

  class DiscardableWithMaxBlockedJob < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, on_conflict: :discard, max_blocked: 5
  end

  class DiscardableThrottledJob < NonOverlappingJob
    limits_concurrency to: 2, key: ->(job_result, **) { job_result }, on_conflict: :discard
  end

  class NonOverlappingGroupedJob1 < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, group: "MyGroup"
  end

  class NonOverlappingGroupedJob2 < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, group: "MyGroup"
  end

  class DiscardableNonOverlappingGroupedJob1 < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, group: "DiscardingGroup", on_conflict: :discard
  end

  class DiscardableNonOverlappingGroupedJob2 < NonOverlappingJob
    limits_concurrency key: ->(job_result, **) { job_result }, group: "DiscardingGroup", on_conflict: :discard
  end

  setup do
    @result = JobResult.create!(queue_name: "default")
    @discarded_concurrent_error = SolidQueue::Job::EnqueueError.new(
      "Dispatched job discarded due to concurrent configuration."
    )
  end

  test "enqueue does not reload the job to create its execution" do
    job_selects = []
    callback = ->(*, payload) do
      # Skip the schema lookups Active Record runs the first time it uses the table
      job_selects << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].match?(/\ASELECT .*solid_queue_jobs/i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      AddToBufferJob.perform_later(1)
      AddToBufferJob.set(wait: 1.minute).perform_later(2)
      2.times { NonOverlappingJob.perform_later(@result) }
    end

    assert SolidQueue::BlockedExecution.exists?

    assert_empty job_selects
  end

  test "enqueue active job to be executed right away" do
    active_job = AddToBufferJob.new(1).set(priority: 8, queue: "test")

    assert_ready do
      SolidQueue::Job.enqueue(active_job)
    end

    solid_queue_job = SolidQueue::Job.last
    assert solid_queue_job.ready?
    assert_equal :ready, solid_queue_job.status
    assert_equal solid_queue_job.id, active_job.provider_job_id
    assert_equal 8, solid_queue_job.priority
    assert_equal "test", solid_queue_job.queue_name
    assert_equal "AddToBufferJob", solid_queue_job.class_name
    assert Time.now >= solid_queue_job.scheduled_at
    assert_equal [ 1 ], solid_queue_job.arguments["arguments"]

    execution = SolidQueue::ReadyExecution.last
    assert_equal solid_queue_job, execution.job
    assert_equal "test", execution.queue_name
    assert_equal 8, execution.priority
  end

  test "enqueue active job to be scheduled in the future" do
    active_job = AddToBufferJob.new(1).set(priority: 8, queue: "test")

    assert_scheduled do
      SolidQueue::Job.enqueue(active_job, scheduled_at: 5.minutes.from_now)
    end

    solid_queue_job = SolidQueue::Job.last
    assert solid_queue_job.scheduled?
    assert_equal :scheduled, solid_queue_job.status
    assert_equal 8, solid_queue_job.priority
    assert_equal "test", solid_queue_job.queue_name
    assert_equal "AddToBufferJob", solid_queue_job.class_name
    assert Time.now < solid_queue_job.scheduled_at
    assert_equal [ 1 ], solid_queue_job.arguments["arguments"]

    execution = SolidQueue::ScheduledExecution.last
    assert_equal solid_queue_job, execution.job
    assert_equal "test", execution.queue_name
    assert_equal 8, execution.priority
    assert_equal solid_queue_job.scheduled_at, execution.scheduled_at
  end

  test "enqueue jobs within a connected_to block for the primary DB" do
    ShardedRecord.connected_to(role: :writing, shard: :shard_two) do
      ShardedJobResult.create!(value: "in shard two")
      AddToBufferJob.perform_later("enqueued within block")
    end

    job = SolidQueue::Job.last
    assert_equal "enqueued within block", job.arguments.dig("arguments", 0)
  end

  test "enqueue jobs without concurrency controls" do
    active_job = AddToBufferJob.perform_later(1)
    assert_nil active_job.concurrency_limit
    assert_nil active_job.concurrency_key

    job = SolidQueue::Job.last
    assert_nil job.concurrency_limit
    assert_not job.concurrency_limited?
  end

  test "enqueue jobs with concurrency controls" do
    active_job = NonOverlappingJob.perform_later(@result, name: "A")
    assert_equal 1, active_job.concurrency_limit
    assert_equal "SolidQueue::JobTest::NonOverlappingJob/JobResult/#{@result.id}", active_job.concurrency_key

    job = SolidQueue::Job.last
    assert_equal active_job.concurrency_limit, job.concurrency_limit
    assert_equal active_job.concurrency_key, job.concurrency_key
  end

  test "block jobs when concurrency limits are reached" do
    assert_ready do
      NonOverlappingJob.perform_later(@result, name: "A")
    end

    assert_blocked do
      NonOverlappingJob.perform_later(@result, name: "B")
    end

    blocked_execution = SolidQueue::BlockedExecution.last
    assert blocked_execution.expires_at <= SolidQueue.default_concurrency_control_period.from_now
  end

  test "skips jobs with on_conflict set to discard when concurrency limits are reached" do
    assert_job_counts(ready: 1) do
      DiscardableNonOverlappingJob.perform_later(@result, name: "A")
      DiscardableNonOverlappingJob.perform_later(@result, name: "B")
    end
  end

  test "block jobs up to max_blocked, then discard further conflicts" do
    assert_ready do
      BoundedBlockedJob.perform_later(@result, name: "ready")
    end

    assert_blocked do
      BoundedBlockedJob.perform_later(@result, name: "blocked")
    end

    # Cap is hit: the next two jobs should be silently discarded
    assert_job_counts do
      BoundedBlockedJob.perform_later(@result, name: "discarded-1")
      BoundedBlockedJob.perform_later(@result, name: "discarded-2")
    end
  end

  test "discard jobs over max_blocked without taking a slot or locking the key" do
    skip_unless_discarding_before_locking

    BoundedBlockedJob.perform_later(@result, name: "ready")
    BoundedBlockedJob.perform_later(@result, name: "blocked")

    adapter = SolidQueue::Job.database_adapter
    adapter.stubs(:take_slot).raises("took a slot")
    adapter.stubs(:lock_concurrency_key).raises("locked the key")
    assert_job_counts do
      BoundedBlockedJob.perform_later(@result, name: "discarded")
    end
  ensure
    adapter&.unstub(:take_slot)
    adapter&.unstub(:lock_concurrency_key)
  end

  test "transactions discarding jobs over max_blocked don't wait for each other" do
    skip_unless_discarding_before_locking

    BoundedBlockedJob.perform_later(@result, name: "ready")
    BoundedBlockedJob.perform_later(@result, name: "blocked")

    finish = 2.times.map { in_open_transaction { enqueue_now BoundedBlockedJob.new(@result, name: "discarded") } }
    assert_equal 2, SolidQueue::Job.count
  ensure
    finish&.each { |transaction| transaction.call(:commit) }
  end

  test "the blocked job a discarded one counts on is released after the discarding transaction ends" do
    skip_unless_discarding_before_locking

    %i[ commit rollback ].each do |outcome|
      running = SolidQueue::Job.find(BoundedBlockedJob.perform_later(@result, name: "ready").provider_job_id)
      blocked = SolidQueue::Job.find(BoundedBlockedJob.perform_later(@result, name: "blocked").provider_job_id)
      finish = in_open_transaction { enqueue_now BoundedBlockedJob.new(@result, name: "discarded") }

      # The running job finishes. The blocked one waits for the open transaction
      running.unblock_next_blocked_job
      assert blocked.reload.blocked?, outcome

      finish.call(outcome)
      assert blocked.reload.ready?, outcome
    ensure
      finish&.call(outcome)
      SolidQueue::Job.destroy_all
      SolidQueue::Semaphore.delete_all
    end
  end

  test "the blocked job stays blocked after a discarding transaction commits if the slot is still taken" do
    skip_unless_discarding_before_locking

    BoundedBlockedJob.perform_later(@result, name: "ready")
    blocked = SolidQueue::Job.find(BoundedBlockedJob.perform_later(@result, name: "blocked").provider_job_id)

    in_open_transaction { enqueue_now BoundedBlockedJob.new(@result, name: "discarded") }.call(:commit)
    assert blocked.reload.blocked?
  end

  test "max_blocked works with keys that look like SQL placeholders" do
    assert_ready { BoundedBlockedOddKeyJob.perform_later(@result, name: "ready") }
    assert_blocked { BoundedBlockedOddKeyJob.perform_later(@result, name: "blocked") }
    assert_job_counts { BoundedBlockedOddKeyJob.perform_later(@result, name: "discarded") }
  end

  test "a job over max_blocked takes a slot that's free" do
    BoundedBlockedJob.perform_later(@result, name: "ready")
    BoundedBlockedJob.perform_later(@result, name: "blocked")

    # The semaphore expires and maintenance deletes it, freeing the slot while the blocked job is still waiting
    travel 1.day do
      SolidQueue::Semaphore.delete_expired(100)

      assert_ready do
        BoundedBlockedJob.perform_later(@result, name: "takes the free slot")
      end
    end
  end

  test "max_blocked cap reopens after the blocked job is released" do
    ready_active_job = BoundedBlockedJob.perform_later(@result, name: "ready")
    BoundedBlockedJob.perform_later(@result, name: "blocked-1")
    ready_job, blocked_job = SolidQueue::Job.last(2)

    # Cap full: this enqueue is discarded
    assert_job_counts do
      BoundedBlockedJob.perform_later(@result, name: "discarded")
    end

    # Discarding the ready job signals the semaphore and promotes the blocked one.
    # Net: ready_job destroyed (-1 Job), BlockedExecution -1, ReadyExecution unchanged
    # (one destroyed for ready_job, one created from promotion).
    assert_job_counts(blocked: -1) do
      ready_job.discard
    end
    assert blocked_job.reload.ready?

    # Cap is now empty; a fresh enqueue should block again, not be discarded
    assert_blocked do
      BoundedBlockedJob.perform_later(@result, name: "newly-blocked")
    end
  end

  test "max_blocked enforces the cap independently per concurrency key" do
    another_result = JobResult.create!(queue_name: "default")

    BoundedBlockedJob.perform_later(@result, name: "ready-a")
    BoundedBlockedJob.perform_later(another_result, name: "ready-b")

    assert_job_counts(blocked: 2) do
      BoundedBlockedJob.perform_later(@result, name: "blocked-a")
      BoundedBlockedJob.perform_later(another_result, name: "blocked-b")
    end

    # Both keys are at cap; further enqueues for either key get discarded
    assert_job_counts do
      BoundedBlockedJob.perform_later(@result, name: "discarded-a")
      BoundedBlockedJob.perform_later(another_result, name: "discarded-b")
    end
  end

  test "max_blocked respects concurrency_limit > 1" do
    # to: 2, max_blocked: 2 => up to 2 ready + up to 2 blocked
    assert_job_counts(ready: 2) do
      BoundedBlockedThrottledJob.perform_later(@result, name: "ready-1")
      BoundedBlockedThrottledJob.perform_later(@result, name: "ready-2")
    end

    assert_job_counts(blocked: 2) do
      BoundedBlockedThrottledJob.perform_later(@result, name: "blocked-1")
      BoundedBlockedThrottledJob.perform_later(@result, name: "blocked-2")
    end

    assert_job_counts do
      BoundedBlockedThrottledJob.perform_later(@result, name: "discarded")
    end
  end

  test "max_blocked is a no-op when on_conflict is :discard" do
    # max_blocked is only consulted on the :block path; with :discard, every
    # conflict is destroyed regardless of how many are allegedly "allowed".
    assert_job_counts(ready: 1) do
      DiscardableWithMaxBlockedJob.perform_later(@result, name: "ready")
      DiscardableWithMaxBlockedJob.perform_later(@result, name: "would-have-blocked-if-cap-applied")
    end
  end

  test "block jobs in the same concurrency group when concurrency limits are reached" do
    assert_ready do
      active_job = NonOverlappingGroupedJob1.perform_later(@result, name: "A")
      assert_equal 1, active_job.concurrency_limit
      assert_equal "MyGroup/JobResult/#{@result.id}", active_job.concurrency_key
    end

    assert_blocked do
      active_job = NonOverlappingGroupedJob2.perform_later(@result, name: "B")
      assert_equal 1, active_job.concurrency_limit
      assert_equal "MyGroup/JobResult/#{@result.id}", active_job.concurrency_key
    end
  end

  test "skips jobs with on_conflict set to discard in the same concurrency group when concurrency limits are reached" do
    assert_job_counts(ready: 1) do
      active_job = DiscardableNonOverlappingGroupedJob1.perform_later(@result, name: "A")
      assert_equal 1, active_job.concurrency_limit
      assert_equal "DiscardingGroup/JobResult/#{@result.id}", active_job.concurrency_key

      active_job = DiscardableNonOverlappingGroupedJob2.perform_later(@result, name: "B")
      assert_equal 1, active_job.concurrency_limit
      assert_equal "DiscardingGroup/JobResult/#{@result.id}", active_job.concurrency_key
    end
  end

  test "enqueue scheduled job with concurrency controls and on_conflict set to discard" do
    assert_ready do
      DiscardableNonOverlappingJob.perform_later(@result, name: "A")
    end

    assert_scheduled do
      DiscardableNonOverlappingJob.set(wait: 5.minutes).perform_later(@result, name: "B")
    end

    scheduled_job = SolidQueue::Job.last

    travel_to 10.minutes.from_now

    # The scheduled job is not enqueued because it conflicts with
    # the first one and is discarded
    assert_equal 0, SolidQueue::ScheduledExecution.dispatch_next_batch(10)
    assert_nil SolidQueue::Job.find_by(id: scheduled_job.id)
  end

  test "enqueue jobs in bulk" do
    active_jobs = [
      AddToBufferJob.new(2),
      AddToBufferJob.new(6).set(wait: 2.minutes),
      NonOverlappingJob.new(@result),
      StoreResultJob.new(42),
      AddToBufferJob.new(4),
      NonOverlappingGroupedJob1.new(@result),
      AddToBufferJob.new(6).set(wait: 3.minutes),
      NonOverlappingJob.new(@result),
      NonOverlappingGroupedJob2.new(@result)
    ]

    assert_job_counts(ready: 5, scheduled: 2, blocked: 2) do
      ActiveJob.perform_all_later(active_jobs)
    end

    jobs = SolidQueue::Job.last(9)
    assert_equal active_jobs.map(&:provider_job_id).sort, jobs.pluck(:id).sort
    assert active_jobs.all?(&:successfully_enqueued?)
  end

  test "enqueues jobs in bulk with concurrency controls and some set to discard" do
    active_jobs = [
      AddToBufferJob.new(2),
      DiscardableNonOverlappingJob.new(@result),
      NonOverlappingJob.new(@result),
      AddToBufferJob.new(6).set(wait: 2.minutes),
      NonOverlappingJob.new(@result),
      DiscardableNonOverlappingJob.new(@result) # this one won't be enqueued
    ]
    not_enqueued = active_jobs.last

    assert_job_counts(ready: 3, scheduled: 1, blocked: 1) do
      ActiveJob.perform_all_later(active_jobs)
    end

    jobs = SolidQueue::Job.last(5)
    assert_equal active_jobs.without(not_enqueued).map(&:provider_job_id).sort, jobs.pluck(:id).sort
    assert active_jobs.without(not_enqueued).all?(&:successfully_enqueued?)

    assert_nil not_enqueued.provider_job_id
    assert_not not_enqueued.successfully_enqueued?
  end

  test "enqueue jobs in bulk acquiring their concurrency locks by key" do
    results = 3.times.map { JobResult.create!(queue_name: "default") }

    # Two jobs for each key, with the keys in descending order
    active_jobs = (results.reverse + results.reverse).map { |result| NonOverlappingJob.new(result) }

    if SolidQueue::Record.connection.adapter_name == "PostgreSQL" && ActiveRecord.version >= Gem::Version.new("8.0")
      # The semaphores for the whole set are created or locked by one statement, by key
      locked = []
      callback = ->(*, payload) { locked.concat(JSON.parse(payload[:binds].first.value).pluck("key")) if payload[:name] == "SolidQueue::Semaphore Create All" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { ActiveJob.perform_all_later(active_jobs) }

      assert_equal active_jobs.map(&:concurrency_key).uniq.sort, locked
    else
      acquired = []
      SolidQueue::Semaphore.stubs(:wait).with { |job| acquired << [ job.concurrency_key, job.id ] }.returns(true)
      ActiveJob.perform_all_later(active_jobs)

      # By key and, within a key, in the order they were enqueued
      assert_equal 6, acquired.size
      assert_equal acquired.sort, acquired
    end
  end

  test "discard ready job" do
    AddToBufferJob.perform_later(1)
    job = SolidQueue::Job.last

    assert_job_counts ready: -1 do
      job.discard
    end
  end

  test "discard blocked job" do
    NonOverlappingJob.perform_later(@result, name: "ready")
    NonOverlappingJob.perform_later(@result, name: "blocked")
    ready_job, blocked_job = SolidQueue::Job.last(2)
    semaphore = SolidQueue::Semaphore.last

    travel_to 10.minutes.from_now

    assert_no_changes -> { semaphore.value }, -> { semaphore.expires_at } do
      assert_job_counts blocked: -1 do
        blocked_job.discard
      end
    end
  end

  test "try to discard claimed job" do
    StoreResultJob.perform_later(42, pause: 2.seconds)
    job = SolidQueue::Job.last

    worker = SolidQueue::Worker.new(queues: "background").tap(&:start)
    wait_while_with_timeout(2.seconds) { !job.reload.claimed? }

    assert_no_difference -> { SolidQueue::Job.count }, -> { SolidQueue::ClaimedExecution.count } do
      assert_raises SolidQueue::Execution::UndiscardableError do
        job.discard
      end
    end

    worker.stop
  ensure
    kill_running_jobs_in(worker)
  end

  test "discard scheduled job" do
    AddToBufferJob.set(wait: 5.minutes).perform_later
    job = SolidQueue::Job.last

    assert_job_counts scheduled: -1 do
      job.discard
    end
  end

  test "release blocked locks when discarding a ready job" do
    NonOverlappingJob.perform_later(@result, name: "ready")
    NonOverlappingJob.perform_later(@result, name: "blocked")
    ready_job, blocked_job = SolidQueue::Job.last(2)
    semaphore = SolidQueue::Semaphore.last

    assert ready_job.ready?
    assert blocked_job.blocked?

    travel_to 10.minutes.from_now

    assert_changes -> { semaphore.reload.expires_at } do
      assert_job_counts blocked: -1 do
        ready_job.discard
      end
    end

    assert blocked_job.reload.ready?
  end

  test "discard jobs by execution type in bulk" do
    active_jobs = [
      AddToBufferJob.new(2),
      AddToBufferJob.new(6).set(wait: 2.minutes),
      NonOverlappingJob.new(@result),
      StoreResultJob.new(42),
      AddToBufferJob.new(4),
      NonOverlappingGroupedJob1.new(@result),
      AddToBufferJob.new(6).set(wait: 3.minutes),
      NonOverlappingJob.new(@result),
      NonOverlappingGroupedJob2.new(@result)
    ]

    assert_job_counts(ready: 5, scheduled: 2, blocked: 2) do
      ActiveJob.perform_all_later(active_jobs)
    end

    assert_job_counts(blocked: -2) do
      SolidQueue::BlockedExecution.discard_all_from_jobs(SolidQueue::Job.all)
    end

    assert_job_counts(ready: -5) do
      SolidQueue::ReadyExecution.discard_all_from_jobs(SolidQueue::Job.all)
    end

    assert_job_counts(scheduled: -2) do
      SolidQueue::ScheduledExecution.discard_all_from_jobs(SolidQueue::Job.all)
    end
  end

  test "raise EnqueueError when there's an ActiveRecordError" do
    SolidQueue::Job.stubs(:create!).raises(ActiveRecord::Deadlocked)

    assert_raises SolidQueue::Job::EnqueueError do
      active_job = AddToBufferJob.new(1).set(priority: 8, queue: "test")
      SolidQueue::Job.enqueue(active_job)
    end

    assert_raises SolidQueue::Job::EnqueueError do
      AddToBufferJob.perform_later(1)
    end
  end

  test "enqueue successfully inside a rolled-back transaction in the app DB" do
    # Doesn't work when enqueue_after_transaction_commit is enabled
    skip if ActiveJob::Base.respond_to?(:enqueue_after_transaction_commit) &&
            [ true, :default ].include?(ActiveJob::Base.enqueue_after_transaction_commit)
    assert_difference -> { SolidQueue::Job.count } do
      assert_no_difference -> { JobResult.count } do
        JobResult.transaction do
          JobResult.create!(queue_name: "default", value: "this will be rolled back")
          StoreResultJob.perform_later("enqueued inside a rolled back transaction")
          raise ActiveRecord::Rollback
        end
      end
    end

    job = SolidQueue::Job.last
    assert_equal "enqueued inside a rolled back transaction", job.arguments.dig("arguments", 0)
  end

  test "enqueue_all assigns scheduled_at if missing" do
    freeze_time do
      active_jobs = [
        AddToBufferJob.new(1),
        AddToBufferJob.new(2).set(wait: 5.minutes)
      ]

      ActiveJob.perform_all_later(active_jobs)

      jobs = SolidQueue::Job.where(active_job_id: active_jobs.map(&:job_id)).order(:id)

      assert_equal Time.current, jobs[0].scheduled_at
      assert_equal 5.minutes.from_now, jobs[1].scheduled_at
    end
  end

  private
    def assert_ready(&block)
      assert_job_counts(ready: 1, &block)
      assert SolidQueue::Job.last.ready?
    end

    def assert_scheduled(&block)
      assert_job_counts(scheduled: 1, &block)
      assert SolidQueue::Job.last.scheduled?
    end

    def assert_blocked(&block)
      assert_job_counts(blocked: 1, &block)
      assert SolidQueue::Job.last.blocked?
    end

    def skip_unless_discarding_before_locking
      skip "only PostgreSQL, on Active Record 7.2 or later" unless SolidQueue::Record.connection.adapter_name == "PostgreSQL" && SolidQueue::Record.respond_to?(:current_transaction)
    end

    # Active Job 7.2 leaves enqueues made in a transaction for after its commit
    def enqueue_now(active_job)
      SolidQueue::Job.enqueue(active_job)
    end

    # Runs the block in a transaction on another connection and leaves it open.
    # Returns a lambda that ends it, with :commit or :rollback.
    def in_open_transaction(&block)
      opened, outcome = Queue.new, Queue.new
      thread = Thread.new do
        SolidQueue::Record.connection_pool.with_connection do
          SolidQueue::Record.transaction do
            block.call
            opened << true
            raise ActiveRecord::Rollback if outcome.pop == :rollback
          end
        end
      ensure
        opened << true
      end
      Timeout.timeout(5) { opened.pop }

      ->(result) { outcome << result; thread.join }
    end

    def assert_job_counts(ready: 0, scheduled: 0, blocked: 0, &block)
      assert_difference -> { SolidQueue::Job.count }, +(ready + scheduled + blocked) do
        assert_difference -> { SolidQueue::ReadyExecution.count }, +ready do
          assert_difference -> { SolidQueue::ScheduledExecution.count }, +scheduled do
            assert_difference -> { SolidQueue::BlockedExecution.count }, +blocked, &block
          end
        end
      end
    end
end
