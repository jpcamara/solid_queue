# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module Unblocking
        # Hands the job's slot to the next job of its class blocked on its key,
        # in one statement, or gives it back to the semaphore. The slot is left
        # taken rather than given back and taken again, since a statement can
        # change a row only once. The semaphore is locked before the blocked
        # execution, as giving the slot back first does.
        #
        # Only for jobs that recorded their semaphore, whose class loads, on a
        # connection that allows writes, with SKIP LOCKED on.
        def unblock_next(job)
          return super unless job.acquired_semaphore_id.present? && job.job_class.present? && SolidQueue.use_skip_locked && unblockable_on_connection?

          signalled, successor_id = unblock_in_one_statement(job)

          if successor_id
            SolidQueue.instrument(:release_blocked, job_id: successor_id, concurrency_key: job.concurrency_key, released: true)
            true
          elsif signalled
            # One it couldn't hand the slot to, or blocked while it waited
            job.release_next_blocked_job
          end
        end

        private
          def unblockable_on_connection?
            Job.with_connection { |connection| !connection.preventing_writes? }
          end

          # Returns the semaphore's id, nil if it expired, and the id of the job
          # handed the slot, if any
          def unblock_in_one_statement(job)
            Job.with_connection do |connection|
              binds = []
              bind = ->(value, model, attribute) do
                binds << ActiveRecord::Relation::QueryAttribute.new(attribute.to_s, value, model.type_for_attribute(attribute))
                "CAST($#{binds.size} AS #{model.columns_hash[attribute.to_s].sql_type})"
              end
              jobs, semaphores, blocked = Job.quoted_table_name, Semaphore.quoted_table_name, BlockedExecution.quoted_table_name
              key, now = bind.(job.concurrency_key, Job, :concurrency_key), bind.(Time.current, ReadyExecution, :created_at)
              lock_key = Job::ConcurrencyControls::CONCURRENCY_LOCK_KEY
              semaphore_id = bind.(job.acquired_semaphore_id, Semaphore, :id)
              lock = "',#{connection.quote_string(lock_key.to_json)}:{\"semaphore_id\":' || semaphore.id || ',\"limit\":' || #{bind.(job.concurrency_limit, Semaphore, :value)} || '}}'"

              # select_all doesn't clear the query cache, as a write would
              ActiveRecord::Base.clear_query_caches_for_current_thread if connection.pool.dirties_query_cache

              connection.select_all(<<~SQL.squish, "#{Job.name} Unblock", binds, preparable: true).rows.first
                WITH held AS (
                  SELECT id FROM #{semaphores} WHERE id = #{semaphore_id} AND key = #{key} AND value >= 0 FOR UPDATE
                ), next AS (
                  SELECT id, job_id FROM #{blocked} WHERE concurrency_key = #{key} AND EXISTS (SELECT 1 FROM held)
                  ORDER BY priority ASC, job_id ASC LIMIT 1 FOR UPDATE SKIP LOCKED
                ), successor AS (
                  SELECT next.id, #{jobs}.id AS job_id, #{jobs}.queue_name, #{jobs}.priority
                  FROM next JOIN #{jobs} ON #{jobs}.id = next.job_id
                  WHERE #{jobs}.class_name = #{bind.(job.class_name, Job, :class_name)} AND #{jobs}.concurrency_key = #{key}
                    AND right(#{jobs}.arguments, 1) = '}'
                    AND right(rtrim(left(#{jobs}.arguments, -1), E' \\t\\n\\r'), 1) <> '{'
                    AND position('#{connection.quote_string(lock_key)}' in #{jobs}.arguments) = 0
                ), semaphore AS (
                  UPDATE #{semaphores} SET value = value + CASE WHEN EXISTS (SELECT 1 FROM successor) THEN 0 ELSE 1 END,
                    expires_at = #{bind.(job.concurrency_duration.from_now, Semaphore, :expires_at)}
                  WHERE id = #{semaphore_id} AND value < #{bind.(job.acquired_concurrency_limit || job.concurrency_limit, Semaphore, :value)}
                  RETURNING id
                ), job AS (
                  UPDATE #{jobs} SET arguments = left(arguments, -1) || #{lock}
                  FROM semaphore, successor WHERE #{jobs}.id = successor.job_id
                ), ready AS (
                  INSERT INTO #{ReadyExecution.quoted_table_name} (job_id, queue_name, priority, created_at)
                  SELECT successor.job_id, successor.queue_name, successor.priority, #{now} FROM successor, semaphore
                ), released AS (
                  DELETE FROM #{blocked} USING successor, semaphore WHERE #{blocked}.id = successor.id
                )
                SELECT semaphore.id, successor.job_id FROM semaphore LEFT JOIN successor ON TRUE
              SQL
            end
          end
      end
    end
  end
end
