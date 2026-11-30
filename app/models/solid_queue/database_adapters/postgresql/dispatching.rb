# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module Dispatching
        # Limited jobs dispatched after their insert, like scheduled jobs coming
        # due or retries, take their slots for the whole set, by key then id.
        # Then a statement each records the slots, makes ready, blocks and
        # deletes the discarded. A discarded job in a batch is destroyed
        # instead, so its batch checks whether it has finished.
        def dispatch_limited(jobs)
          return super unless slots_takeable_for_all?(jobs)

          Job.with_connection do |connection|
            connection.transaction do
              slots = take_all_slots(connection, jobs.sort_by(&:id), batches_of: [])

              record_slots(connection, jobs.select { |job| slots[job] }, slots)
              ReadyExecution.create_all_from_jobs(jobs.select { |job| slots[job] }) if jobs.any? { |job| slots[job] }
              block_all(jobs.select { |job| slots[job].nil? })
              discard_all(jobs.select { |job| slots[job] == false })
            end
          end
        end

        private
          def record_slots(connection, jobs, slots)
            return if jobs.empty?

            type = Job.type_for_attribute(:arguments)
            rows = jobs.map do |job|
              job.arguments[Job::ConcurrencyControls::CONCURRENCY_LOCK_KEY] = slots[job]
              { id: job.id, arguments: type.serialize(job.arguments) }
            end

            connection.exec_update(<<~SQL.squish, "#{Job.name} Update All", [ json_bind(rows) ])
              UPDATE #{Job.quoted_table_name} SET arguments = recorded.arguments
              FROM json_to_recordset($1::json) AS recorded(id bigint, arguments text)
              WHERE #{Job.quoted_table_name}.id = recorded.id
            SQL
          end

          def discard_all(jobs)
            batched, unbatched = jobs.partition(&:batched?)
            Job.where(id: unbatched.map(&:id)).delete_all if unbatched.any?
            batched.each(&:destroy)
          end
      end
    end
  end
end
