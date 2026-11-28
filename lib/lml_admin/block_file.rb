# frozen_string_literal: true

module LmlAdmin
  # A file of `key: value` blocks separated by `---` lines, sent to one of the
  # API's bulk_update endpoints - venues or gigs, which answer the same way:
  # the blocks back, each with a `result:` line, and an `error:` line where one
  # failed.
  #
  # The API caps how many blocks one request may hold, so a bigger file goes in
  # batches and the answers are joined back into one file in the same order.
  # The answer goes to stdout, so it can be redirected, fixed and sent again;
  # the count of each result goes to stderr.
  class BlockFile
    FAILED = %w[invalid not_found].freeze

    # Blocks start at a `---` line. Anything before the first one is a block too,
    # so a single entry does not need a separator.
    def self.split(content)
      content.lines.slice_before(/\A---/).map(&:join)
    end

    # Anything that is not blank, a comment or the separator.
    def self.entry?(block)
      block.lines.any? do |line|
        text = line.strip
        !(text.empty? || text.start_with?("#") || text.start_with?("---"))
      end
    end

    # `-` means stdin, so a file can be piped in.
    def self.read(path)
      path == "-" ? $stdin.read : File.read(path)
    end

    def initialize(client:, out:, path:, batch_size:, params: {})
      @client = client
      @out = out
      @path = path
      @batch_size = batch_size
      @params = params
    end

    # Returns the exit status: 1 if any block failed, so a script notices
    # without parsing the answer.
    def deliver(content)
      answered = batches(self.class.split(content)).map { |batch| @client.post_text(@path, batch.join, @params) }
      answered = answered.join
      @out.raw(answered)
      summarise(answered)
    end

    private

    # Blank and comment-only blocks ride along with the entries beside them, so
    # the joined answer keeps every line of the file in its place.
    def batches(blocks)
      batches = [[]]
      count = 0
      blocks.each do |block|
        if self.class.entry?(block)
          if count == @batch_size
            batches << []
            count = 0
          end
          count += 1
        end
        batches.last << block
      end
      batches
    end

    def summarise(answered)
      results = answered.scan(/^result:\s*(\S+)/).flatten.tally
      @out.note(results.sort.map { |result, count| "#{result}: #{count}" }.join(", "))
      (results.keys & FAILED).any? ? 1 : 0
    end
  end
end
