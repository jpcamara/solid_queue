# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module BulkEnqueuing
        # Due limited jobs take their slots for the whole set before they're
        # inserted, in two statements: one creates the missing semaphores and
        # locks the others, one takes slots from those. Slots go in the order
        # the jobs were given. A job that would be discarded, without a slot or
        # over its max_blocked, isn't inserted. Batches are locked before
        # semaphores, by key, as single enqueues lock them, so the two don't
        # deadlock.
        def enqueue_all(active_jobs)
          return super unless active_jobs.any?(&:concurrency_limited?)

          # Serialized first, so a job that can't be fails before taking a slot
          job_rows = active_jobs.map { |active_job| Job.attributes_from_active_job(active_job) }
          if slots = take_slots_on_enqueue(active_jobs, job_rows)
            discarded, job_rows = job_rows.partition { |attributes| slots[attributes[:active_job_id]] == false }
            BatchExecution.count_into_batches(discarded.map { |attributes| Job.new(attributes) })

            job_rows.each do |attributes|
              if lock = slots[attributes[:active_job_id]]
                attributes[:arguments] = attributes[:arguments].merge(Job::ConcurrencyControls::CONCURRENCY_LOCK_KEY => lock)
              end
            end
          end

          jobs = Job.create_all_from_rows(job_rows)
          return Job.prepare_all_for_execution(jobs) unless slots

          Job.batch_all(jobs)
          due, not_yet_due = jobs.partition(&:due?)
          dispatch_all_with_slots(due, slots) + Job.schedule_all(not_yet_due)
        end

        private
          def dispatch_all_with_slots(jobs, slots)
            taken, others = jobs.partition { |job| slots.key?(job.active_job_id) }
            return Job.dispatch_all(jobs) if taken.empty?

            ready, blocked = taken.partition { |job| slots[job.active_job_id] }
            ReadyExecution.create_all_from_jobs(ready) if ready.any?
            block_all(blocked)

            (others.any? ? Job.dispatch_all(others) : []) + taken
          end

          # Returns nil when the set can't take its slots this way
          def take_slots_on_enqueue(active_jobs, job_rows)
            limited = job_rows.map { |attributes| Job.new(attributes) }.select { |job| job.concurrency_limited? && job.due? }
            return if limited.empty? || active_jobs.map(&:job_id).uniq.size < active_jobs.size || !slots_takeable_for_all?(limited)

            Job.with_connection { |connection| take_all_slots(connection, limited, batches_of: active_jobs) }.transform_keys(&:active_job_id)
          end

          # Slots go to the jobs on a key in the order given. Returns each job's
          # slot, nil to block it, or false to discard it.
          def take_all_slots(connection, jobs, batches_of:)
            by_key = jobs.group_by(&:concurrency_key).sort.to_h

            lock_batches(connection, batches_of)
            taken = take_slots_for_all(connection, by_key.map { |key, on_key|
              { key:, n: on_key.size, limit: on_key.first.concurrency_limit, expires_at: connection.quoted_date(on_key.first.concurrency_duration.from_now) }
            }, Time.current)
            blocked = count_blocked(connection, by_key.transform_values { |on_key| on_key.reject { |job| job.concurrency_on_conflict.discard? }.filter_map(&:concurrency_max_blocked).max }.compact)

            by_key.each_with_object({}) do |(key, on_key), slots|
              semaphore_id, count = taken[key]
              on_key.each_with_index do |job, index|
                max_blocked = job.concurrency_max_blocked
                slots[job] =
                  if index < count
                    { "semaphore_id" => semaphore_id, "limit" => job.concurrency_limit }
                  elsif job.concurrency_on_conflict.discard?
                    false
                  elsif !blocked.key?(key)
                    nil
                  elsif max_blocked.nil? || blocked[key] < max_blocked
                    # Counting the set's jobs blocked ahead of it
                    blocked[key] += 1
                    nil
                  else
                    false
                  end
              end
            end
          end

          # A limit below 1 would create the semaphore below zero
          def slots_takeable_for_all?(jobs)
            jobs.all? { |job| job.job_class.present? && job.concurrency_limit >= 1 } &&
              jobs.group_by(&:concurrency_key).values.all? { |on_key| on_key.map { |job| [ job.concurrency_limit, job.concurrency_duration ] }.uniq.one? }
          end

          def block_all(jobs)
            BlockedExecution.insert_all(jobs.map { |job| BlockedExecution.attributes_from_job(job).merge(job_id: job.id, expires_at: job.concurrency_duration.from_now) }) if jobs.any?
          end

          # Counted up to the highest cap, after the keys are locked
          def count_blocked(connection, max_blocked_by_key)
            return {} if max_blocked_by_key.empty?

            connection.exec_query(<<~SQL.squish, "#{BlockedExecution.name} Count", [ json_bind(max_blocked_by_key.map { |key, max| { key:, max: } }) ]).rows.to_h
              SELECT wanted.key, (SELECT count(*) FROM (SELECT 1 FROM #{BlockedExecution.quoted_table_name} WHERE concurrency_key = wanted.key LIMIT wanted.max) blocked)
              FROM json_to_recordset($1::json) AS wanted(key text, max integer)
            SQL
          end

          # Single enqueues lock a job's batch before its semaphore, so this does too.
          # Takes jobs or Active Jobs.
          def lock_batches(connection, jobs)
            batch_ids = Batch.migrated? ? jobs.filter_map(&:batch_id).uniq.sort : []
            return if batch_ids.empty?

            connection.exec_query(<<~SQL.squish, "#{Batch.name} Lock All", [ json_bind(batch_ids) ])
              SELECT id FROM #{Batch.quoted_table_name}
              WHERE id IN (SELECT value::bigint FROM json_array_elements_text($1::json)) ORDER BY id FOR NO KEY UPDATE
            SQL
          end

          def json_bind(rows)
            ActiveRecord::Relation::QueryAttribute.new("rows", rows.to_json, ActiveRecord::Type::String.new)
          end

          def time_bind(time)
            ActiveRecord::Relation::QueryAttribute.new("now", time, Semaphore.type_for_attribute(:created_at))
          end
      end
    end
  end
end
