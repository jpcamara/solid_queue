# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql < Base
      include Enqueuing, BulkEnqueuing, Claiming, Finishing, Releasing, Unblocking
      include Clearing, ScheduledDispatching
      include Autocommit
      include ClaimCursors
    end
  end
end
