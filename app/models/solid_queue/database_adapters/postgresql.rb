# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql < Base
      include Enqueuing, BulkEnqueuing, Dispatching, ScheduledDispatching, Claiming, Finishing, Releasing, Unblocking
      include Semaphores, Clearing
      include Autocommit
      include ClaimCursors
    end
  end
end
