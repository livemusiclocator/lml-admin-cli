# frozen_string_literal: true

require "optparse"

module LmlAdmin
  # `gigs bulk-update`: a clipper file sent to /v1/admin/gigs/bulk_update,
  # which keeps no upload and answers with the same entries, each given a
  # `result:` line - created, updated, deleted, not_found or invalid - and an
  # `error:` line where one failed. An entry that became one gig comes back
  # with its `id:`, so the answer is the file to keep and send next time.
  #
  # `gigs clipper` -> edit -> `gigs bulk-update` is the round trip.
  class GigBlocks
    PATH = "/v1/admin/gigs/bulk_update"

    # The API's limit per request: entries with an internal description each
    # ask OpenAI for genre suggestions inside it.
    BATCH_SIZE = 100

    def initialize(cli, argv, out)
      @cli = cli
      @argv = argv
      @out = out
    end

    def bulk_update
      options = parse_options
      return usage_error("Which file? Pass --file PATH, or --file - to read stdin.") if options[:file].nil?

      content = BlockFile.read(options[:file])
      if BlockFile.split(content).none? { |block| BlockFile.entry?(block) }
        return usage_error("There are no gigs in #{options[:file]}.")
      end

      params = { "venue_id" => options[:venue_id], "source" => options[:source] || "cli" }
      BlockFile.new(client: @cli.client, out: @out, path: PATH, batch_size: BATCH_SIZE, params: params)
               .deliver(content)
    end

    private

    def parse_options
      options = {}
      OptionParser.new do |parser|
        parser.on("--file PATH") { |value| options[:file] = value }
        parser.on("--venue-id ID") { |value| options[:venue_id] = value }
        parser.on("--source SOURCE") { |value| options[:source] = value }
      end.parse!(@argv)
      options
    end

    def usage_error(message)
      @out.error(message)
      @out.puts("Run `lml help` for the full list.")
      2
    end
  end
end
