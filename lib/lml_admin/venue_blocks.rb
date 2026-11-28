# frozen_string_literal: true

require "optparse"

module LmlAdmin
  # `venues export` and `venues bulk-update`: venues as `key: value` blocks
  # separated by `---` lines, the same shape clipper uses for gigs.
  #
  # What export prints, bulk-update reads, and what bulk-update prints is the
  # same file again with a `result:` line in every block - so a file can go out,
  # be edited, come back, and have its failures fixed and sent again whole.
  class VenueBlocks
    EXPORT_PATH = "/v1/admin/venues/export"
    BULK_UPDATE_PATH = "/v1/admin/venues/bulk_update"

    # The API refuses more than this in one request, because every venue is
    # saved inside it. Bigger files are sent in batches and the answers joined.
    BATCH_SIZE = 500

    # The most the API returns in one page of export.
    PAGE_SIZE = 100

    FAILED = %w[invalid not_found].freeze
    UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

    def initialize(cli, argv, out)
      @cli = cli
      @argv = argv
      @out = out
    end

    # The API pages its export like every other listing. --page asks for one
    # page; without it every page is fetched in turn and printed as one file.
    def export
      options = parse_export_options
      if options.key?("page")
        @out.raw(@cli.client.get_text(EXPORT_PATH, options))
      else
        export_every_page(options)
      end
      0
    end

    # Prints the answered blocks to stdout and a count of each result to
    # stderr. Exits 1 if any block failed, so a script notices without parsing.
    def bulk_update
      options = parse_bulk_update_options
      return usage_error("Which file? Pass --file PATH, or --file - to read stdin.") if options[:file].nil?

      content = read(options[:file])
      content = self.class.from_csv(content) if options[:csv]
      blocks = self.class.split(content)
      return usage_error("There are no venues in #{options[:file]}.") if blocks.none? { |block| venue?(block) }

      answered = batches(blocks).map { |batch| @cli.client.post_text(BULK_UPDATE_PATH, batch.join) }.join
      @out.raw(answered)
      summarise(answered)
    end

    # Blocks start at a `---` line. Anything before the first one is a block too,
    # so a single venue does not need a separator.
    def self.split(content)
      content.lines.slice_before(/\A---/).map(&:join)
    end

    # A spreadsheet export into blocks: an `id` (or `venue_id`) column, and a
    # column for each field to set. Columns that are not fields - a venue_name to
    # tell the rows apart, say - become comments, which the API ignores. A
    # tourism_region_id column holding names rather than ids is read as names.
    def self.from_csv(content)
      rows = load_csv.parse(content, headers: true)
      fields = Resource.find("venues").fields.keys.map(&:to_s) + ["tourism_region"]

      rows.map do |row|
        lines = row.to_h.map do |header, value|
          key = header.to_s.strip.downcase.tr(" ", "_")
          key = "id" if key == "venue_id"
          key = "tourism_region" if key == "tourism_region_id" && !value.to_s.strip.match?(UUID)
          prefix = key == "id" || fields.include?(key) ? "" : "# "
          "#{prefix}#{key}: #{value.to_s.strip}".rstrip
        end
        "---\n#{lines.join("\n")}\n"
      end.join
    end

    # Loaded only for --from-csv. csv left the default gems in ruby 3.4, and this
    # gem keeps to no runtime dependencies, so it is asked for rather than required.
    def self.load_csv
      require "csv"
      CSV
    rescue LoadError
      raise ArgumentError, "--from-csv needs the csv gem. Install it with `gem install csv`."
    end

    private

    # A page short of PAGE_SIZE is the last one.
    def export_every_page(options)
      (1..).each do |page|
        text = @cli.client.get_text(EXPORT_PATH, options.merge("page" => page, "per_page" => PAGE_SIZE))
        @out.raw(text)
        break if text.scan(/^id:/).length < PAGE_SIZE
      end
    end

    def parse_export_options
      options = {}
      OptionParser.new do |parser|
        parser.on("--q QUERY") { |value| options["q"] = value }
        parser.on("--location LOCATION") { |value| options["location"] = value }
        parser.on("--tourism-region-id ID") { |value| options["tourism_region_id"] = value }
        parser.on("--page PAGE") { |value| options["page"] = value }
        parser.on("--per-page COUNT") { |value| options["per_page"] = value }
      end.parse!(@argv)
      options
    end

    def parse_bulk_update_options
      options = {}
      OptionParser.new do |parser|
        parser.on("--file PATH") { |value| options[:file] = value }
        parser.on("--from-csv") { options[:csv] = true }
      end.parse!(@argv)
      options
    end

    # `-` means stdin, so a file can be piped in.
    def read(path)
      path == "-" ? $stdin.read : File.read(path)
    end

    def venue?(block)
      block.lines.any? do |line|
        text = line.strip
        !(text.empty? || text.start_with?("#") || text.start_with?("---"))
      end
    end

    # Blank and comment-only blocks ride along with the venues beside them, so
    # the joined answer keeps every line of the file in its place.
    def batches(blocks)
      batches = [[]]
      count = 0
      blocks.each do |block|
        if venue?(block)
          if count == BATCH_SIZE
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

    def usage_error(message)
      @out.error(message)
      @out.puts("Run `lml help` for the full list.")
      2
    end
  end
end
