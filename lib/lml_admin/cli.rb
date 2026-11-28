# frozen_string_literal: true

require "optparse"

module LmlAdmin
  # Argument parsing and dispatch. Every command ends up as one HTTP call, so
  # this file doubles as a map of the API.
  class CLI
    def initialize(argv, output: nil, client: nil)
      @argv = argv.dup
      @output = output
      @client = client
    end

    # Returns the process exit status.
    def run
      return usage_error("Nothing to do.") if @argv.empty?
      return help if %w[-h --help help].include?(@argv.first)
      return version if %w[-v --version version].include?(@argv.first)

      json = extract_json_flag
      resource_name = @argv.shift
      return check(json) if resource_name == "check"
      return Uploads.new(self, @argv, output(json: json)).run if resource_name == "uploads"

      dispatch(resource_name, json)
    rescue Config::MissingToken, InsecureUrlError, ArgumentError => e
      output(json: false).error(e.message)
      2
    # A mistyped flag is a usage error, not a bug. Without this a typo prints a
    # ruby backtrace, which tells you nothing about which flag you got wrong.
    rescue OptionParser::ParseError => e
      usage_error(e.message)
    rescue Errno::ENOENT => e
      output(json: false).error(e.message)
      2
    rescue ApiError => e
      report(e, json)
      failure_status(e)
    rescue Interrupt
      130
    end

    def client
      @client ||= Client.new(
        base_url: Config.base_url,
        token: Config.token,
        allow_insecure: Config.allow_insecure?,
      )
    end

    private

    def dispatch(resource_name, json)
      # Flags are spelled with hyphens, so `tourism-regions` is the natural guess.
      resource = Resource.find(resource_name.to_s.tr("-", "_"))
      action = @argv.shift
      unless resource.actions.include?(action)
        return usage_error("Expected one of #{resource.actions.join(', ')} after #{resource_name}.")
      end

      send(action.tr("-", "_"), resource, output(json: json))
    end

    def list(resource, out)
      options = parse_list_options(resource)
      payload = client.get(resource.collection_path, options)

      out.collection(payload.fetch(resource.plural), payload.fetch("meta"), resource.columns)
      0
    end

    def show(resource, out)
      id = @argv.shift
      return usage_error("Which #{resource.singular}? Pass its id.") if id.nil?

      out.record(client.get(resource.member_path(id)).fetch(resource.singular))
      0
    end

    # The clipper text for whatever the same filters as `list` select. Prints to
    # stdout so it can be redirected into a file, edited, and sent back through
    # `uploads create` - the same format, both directions.
    def clipper(resource, out)
      out.raw(client.get_text(resource.clipper_path, parse_list_options(resource)))
      0
    end

    # Only venues export - see Resource::ACTIONS and VenueBlocks.
    def export(_resource, out)
      VenueBlocks.new(self, @argv, out).export
    end

    # Venues and gigs - see VenueBlocks and GigBlocks.
    def bulk_update(resource, out)
      command = resource.plural == "gigs" ? GigBlocks : VenueBlocks
      command.new(self, @argv, out).bulk_update
    end

    def create(resource, out)
      attributes, unset = parse_attributes(resource)
      return usage_error("Nothing to create - pass at least #{resource.flag_for(:name)}.") if attributes.empty?

      payload = client.post(resource.collection_path, resource.singular => attributes.merge(unset))
      out.puts("Created #{resource.singular} #{payload.fetch(resource.singular)['id']}") unless out.json?
      out.record(payload.fetch(resource.singular))
      0
    end

    def update(resource, out)
      id = @argv.shift
      return usage_error("Which #{resource.singular}? Pass its id.") if id.nil?

      attributes, unset = parse_attributes(resource)
      return usage_error("Nothing to change. Pass a field to set, or --unset FIELD.") if attributes.empty? && unset.empty?

      payload = client.patch(resource.member_path(id), resource.singular => attributes.merge(unset))
      out.record(payload.fetch(resource.singular))
      0
    end

    # Confirms the token works and says who it belongs to, without changing
    # anything - the first thing to run when an integration misbehaves.
    def check(json)
      out = output(json: json)
      client.get("/v1/admin/acts", "per_page" => 1)
      out.puts("Token accepted by #{Config.base_url}.")
      0
    end

    def parse_list_options(resource)
      options = {}
      OptionParser.new do |parser|
        resource.list_filters.each do |filter|
          parser.on("#{resource.flag_for(filter)} VALUE") { |value| options[filter.to_s] = value }
        end
        parser.on("--page PAGE") { |value| options["page"] = value }
        parser.on("--per-page COUNT") { |value| options["per_page"] = value }
      end.parse!(@argv)
      options
    end

    # Builds the attribute hash from --field value flags, plus --unset field for
    # the fields the API clears when given null.
    def parse_attributes(resource)
      attributes = {}
      unset = {}

      parser = OptionParser.new do |opts|
        resource.fields.each_key do |field|
          opts.on("#{resource.flag_for(field)} VALUE") do |value|
            attributes[field.to_s] = resource.coerce(field, value)
          end
        end
        opts.on("--unset FIELD") do |name|
          field = resource.field_for("--#{name.tr('_', '-')}")
          raise ArgumentError, "#{resource.plural} have no #{name} to unset." if field.nil?

          unset[field.to_s] = nil
        end
      end
      parser.parse!(@argv)

      [attributes, unset]
    end

    def extract_json_flag
      json = @argv.delete("--json")
      !json.nil?
    end

    def report(error, json)
      out = output(json: json)
      out.error("#{error.status}: #{error.message}", error.details)
      upload = error.body["upload"] if error.body.is_a?(Hash)
      out.puts("Upload #{upload['id']} was kept - fix the content and send it again.") if upload
      return unless error.status == 401

      out.puts("Issue or check your token at https://www.livemusiclocator.com.au/backstage/api_tokens")
    end

    # 401 and 403 get their own status so a wrapper script can tell "my token is
    # wrong" apart from "my request was wrong".
    def failure_status(error)
      case error.status
      when 401, 403 then 3
      else 1
      end
    end

    def usage_error(message)
      output(json: false).error(message)
      output(json: false).puts("Run `lml help` for the full list.")
      2
    end

    def output(json:)
      @output || Output.new(json: json)
    end

    def version
      output(json: false).puts("lml-admin-cli #{LmlAdmin::VERSION}")
      0
    end

    def help
      output(json: false).puts(HELP)
      0
    end

    HELP = <<~TEXT
      lml - a command line client for the Live Music Locator admin API

      Usage:
        lml check
        lml uploads create --file PATH [--venue-id ID] [--source NAME] [--json]
        lml uploads list   [--source NAME] [--page N] [--per-page N] [--json]
        lml uploads show   <id> [--json]
        lml <venues|acts> list   [--q QUERY] [--page N] [--per-page N] [--json]
        lml <venues|acts> show   <id> [--json]
        lml <venues|acts> create --name NAME [--field value ...] [--json]
        lml <venues|acts> update <id> [--field value ...] [--unset FIELD] [--json]
        lml gigs list    [--venue-id ID] [--date-from DATE] [--date-to DATE] [--page N] [--json]
        lml gigs show    <id> [--json]
        lml gigs clipper [--venue-id ID] [--date-from DATE] [--date-to DATE]
        lml gigs bulk-update --file PATH [--venue-id ID] [--source NAME]
        lml tourism_regions list [--page N] [--json]
        lml venues export      [--q QUERY] [--location NAME] [--tourism-region-id ID|none] [--page N] [--per-page N]
        lml venues bulk-update --file PATH [--from-csv]

      Examples:
        lml venues list --q tote
        lml venues show 0a1b2c3d-...
        lml venues create --name "The Curtin" --time-zone Australia/Melbourne --capacity 200
        lml venues update 0a1b2c3d-... --capacity 350 --tags "band room,late"
        lml acts create --name "Cash Savage" --country Australia --genres "blues,country"
        lml acts update 0a1b2c3d-... --instagram https://www.instagram.com/cashsavage
        lml acts update 0a1b2c3d-... --unset instagram

        lml tourism_regions list
        lml venues update 0a1b2c3d-... --tourism-region-id 9f8e7d6c-...

        lml gigs list --venue-id 0a1b2c3d-...
        lml gigs list --venue-id 0a1b2c3d-... --date-to 2026-12-31 --per-page 100 --json
        lml gigs clipper --venue-id 0a1b2c3d-... > vine.clipper

        lml uploads create --file friday.clipper --venue-id 0a1b2c3d-... --source cli
        cat friday.clipper | lml uploads create --file - --venue-id 0a1b2c3d-...

      Venue fields:
        #{Resource.find('venues').fields.keys.map { |f| "--#{f.to_s.tr('_', '-')}" }.join(' ')}

      Venue blocks:
        `venues export` prints venues as `key: value` blocks separated by `---`,
        and `venues bulk-update` sends blocks back. Its output is the same file
        with a `result:` line in each block (updated, unchanged, not_found,
        invalid) and an `error:` line where one failed - fix those and send the
        whole file again. A key left out is left alone; `key:` with nothing
        after it clears the field. `tourism_region: Melbourne` takes a name.
        Merged venue ids are followed to the venue they became.

          lml venues export --tourism-region-id none > regions.txt
          $EDITOR regions.txt
          lml venues bulk-update --file regions.txt > results.txt

        --from-csv reads a spreadsheet export instead: an id (or venue_id)
        column and a column per field. Other columns become comments.

      Act fields:
        #{Resource.find('acts').fields.keys.map { |f| "--#{f.to_s.tr('_', '-')}" }.join(' ')}

      Gigs:
        Gigs are written as clipper, never one at a time. `gigs bulk-update`
        sends a file and prints it back with a `result:` line in each entry
        (created, updated, deleted, not_found, invalid), an `error:` line where
        one failed, and the `id:` of each new gig. Nothing is kept on the
        server - the output is the file to keep and send next time. A count of
        each result goes to stderr; the exit status is 1 if any entry failed.
        `uploads create` still makes a kept upload, as the backstage form does.

          lml gigs clipper --venue-id 0a1b2c3d-... > vine.clipper
          $EDITOR vine.clipper
          lml gigs bulk-update --file vine.clipper --venue-id 0a1b2c3d-... > vine.clipper.new

        A listing is upcoming by default; pass --date-from to reach back. Dates
        are YYYY-MM-DD and are checked strictly, because a silently misread date
        means silently missing gigs. Unlike the public API this shows drafts and
        hidden gigs, so you can tell a show is already here before adding it again.

        `clipper` prints the same text as the admin "Download Gigs" button and is
        not paginated - half a clipper file is not a clipper file.

      Authentication:
        LML_ADMIN_TOKEN=lml_admin_...   or ~/.config/lml/credentials (chmod 600)

        There is no --token flag on purpose: arguments show up in `ps` output and
        in your shell history. Issue and revoke tokens in backstage:
        https://www.livemusiclocator.com.au/backstage/api_tokens

      Environment:
        LML_ADMIN_TOKEN     the bearer token to authenticate with
        LML_API_URL         defaults to https://api.lml.live
        LML_ALLOW_INSECURE  set to 1 to allow a plain http base url, for local dev

      Uploads:
        Clipper content, the same format the admin upload form takes. Entries are
        separated by a line of ---, and each entry is `key: value` lines. A gig is
        matched on name, date and venue, so resending a corrected file is safe.

        --venue-id sets the venue for entries that do not name their own with a
        `venue_id:` line. --file - reads standard input.

      Exit status:
        0 fine   1 request rejected   2 bad usage   3 token refused
    TEXT
  end
end
