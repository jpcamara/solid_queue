# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    # Semaphores in an insert-only log. Opt in with the solid_queue:semaphore_log
    # generator's migration, then
    #
    #   SolidQueue.database_adapter = SolidQueue::DatabaseAdapters::PostgresqlWithSemaphoreLog.new
    class PostgresqlWithSemaphoreLog < Postgresql
      include Postgresql::SemaphoreLog
    end
  end
end
