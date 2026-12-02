# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql < Base
      include Enqueuing, BulkEnqueuing, Claiming, Finishing
      include ClaimCursors
    end
  end
end
