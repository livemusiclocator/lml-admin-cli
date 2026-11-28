# frozen_string_literal: true

require "stringio"
require "tempfile"

describe LmlAdmin::VenueBlocks do
  before do
    @io = StringIO.new
    @err = StringIO.new
  end

  def run(*argv)
    output = LmlAdmin::Output.new(io: @io, err: @err)
    status = LmlAdmin::CLI.new(argv, output: output).run
    [status, @io.string]
  end

  def file(content)
    @file = Tempfile.new(["venues", ".txt"])
    @file.write(content)
    @file.close
    @file.path
  end

  # Answers each request with its blocks marked updated, the way the API does.
  def stub_bulk_update(result: "updated")
    stub_request(:post, "https://api.example.test/v1/admin/venues/bulk_update")
      .to_return do |request|
        answered = LmlAdmin::BlockFile.split(request.body).map do |block|
          block.match?(/^id:/) ? "#{block.chomp}\nresult: #{result}\n" : block
        end
        { body: answered.join, headers: { "Content-Type" => "text/plain" } }
      end
  end

  describe "venues export" do
    def stub_export(query, body)
      stub_request(:get, "https://api.example.test/v1/admin/venues/export")
        .with(query: query, headers: { "Accept" => "text/plain, */*" })
        .to_return(body: body, headers: { "Content-Type" => "text/plain" })
    end

    def venues(range)
      range.map { |n| "---\nid: v#{n}\nname: Venue #{n}\n" }.join
    end

    it "prints the blocks untouched, so they can be redirected to a file" do
      blocks = "---\nid: v1\nname: The Tote\ncapacity: 400\n"
      stub_export({ "tourism_region_id" => "none", "page" => "1", "per_page" => "100" }, blocks)

      status, printed = run("venues", "export", "--tourism-region-id", "none")

      expect(status).to eq(0)
      expect(printed).to eq(blocks)
    end

    it "walks every page into one file, stopping at the first short page" do
      stub_const("LmlAdmin::VenueBlocks::PAGE_SIZE", 2)
      first = stub_export({ "page" => "1", "per_page" => "2" }, venues(1..2))
      second = stub_export({ "page" => "2", "per_page" => "2" }, venues(3..4))
      third = stub_export({ "page" => "3", "per_page" => "2" }, venues(5..5))

      _, printed = run("venues", "export")

      expect(printed).to eq(venues(1..5))
      [first, second, third].each { |request| expect(request).to have_been_requested.once }
    end

    it "fetches just the page asked for" do
      request = stub_export({ "page" => "3", "per_page" => "10" }, venues(21..30))

      _, printed = run("venues", "export", "--page", "3", "--per-page", "10")

      expect(printed).to eq(venues(21..30))
      expect(request).to have_been_requested.once
    end

    it "passes the search and location filters on" do
      request = stub_export({ "q" => "tote", "location" => "melbourne", "page" => "1", "per_page" => "100" }, "")

      run("venues", "export", "--q", "tote", "--location", "melbourne")

      expect(request).to have_been_requested
    end
  end

  describe "venues bulk-update" do
    it "sends the file as plain text and prints the answer" do
      request = stub_bulk_update
      path = file("---\nid: v1\ncapacity: 350\n")

      status, printed = run("venues", "bulk-update", "--file", path)

      expect(status).to eq(0)
      expect(printed).to eq("---\nid: v1\ncapacity: 350\nresult: updated\n")
      expect(request.with(headers: { "Content-Type" => "text/plain; charset=utf-8" })).to have_been_requested
    end

    it "counts the results on stderr, so stdout stays a file you can send again" do
      stub_bulk_update
      path = file("---\nid: v1\ncapacity: 350\n---\nid: v2\ncapacity: 120\n")

      _, printed = run("venues", "bulk-update", "--file", path)

      expect(@err.string).to eq("updated: 2\n")
      expect(printed).not_to include("updated: 2")
    end

    it "exits 1 when any block failed, so a script notices" do
      stub_bulk_update(result: "invalid")
      path = file("---\nid: v1\ncapacity: lots\n")

      status, = run("venues", "bulk-update", "--file", path)

      expect(status).to eq(1)
    end

    it "sends a big file in batches the api will take, and joins the answers back up" do
      stub_const("LmlAdmin::VenueBlocks::BATCH_SIZE", 2)
      request = stub_bulk_update
      path = file("# regions\n#{(1..5).map { |n| "---\nid: v#{n}\ncapacity: #{n}\n" }.join}")

      status, printed = run("venues", "bulk-update", "--file", path)

      expect(status).to eq(0)
      expect(request).to have_been_requested.times(3)
      expect(printed).to start_with("# regions\n---\nid: v1\n")
      expect(printed.scan("result: updated").length).to eq(5)
      expect(printed.scan(/^id: (\S+)/).flatten).to eq(%w[v1 v2 v3 v4 v5])
    end

    it "asks for a file" do
      status, printed = run("venues", "bulk-update")

      expect(status).to eq(2)
      expect(printed).to include("Pass --file PATH")
    end

    it "sends nothing when the file holds no venues" do
      request = stub_bulk_update
      path = file("# nothing yet\n")

      status, printed = run("venues", "bulk-update", "--file", path)

      expect(status).to eq(2)
      expect(printed).to include("There are no venues")
      expect(request).not_to have_been_requested
    end

    it "is only a venues thing" do
      status, printed = run("acts", "bulk-update", "--file", "x")

      expect(status).to eq(2)
      expect(printed).to include("Expected one of list, show, create, update")
    end

    describe "from a csv" do
      it "turns each row into a block, the id column first" do
        request = stub_bulk_update
        path = file("venue_id,capacity,lga\nv1,350,City of Yarra\nv2,,\n")

        run("venues", "bulk-update", "--file", path, "--from-csv")

        expect(request.with(body: "---\nid: v1\ncapacity: 350\nlga: City of Yarra\n---\nid: v2\ncapacity:\nlga:\n"))
          .to have_been_requested
      end

      it "keeps columns that are not fields as comments, which the api ignores" do
        request = stub_bulk_update
        path = file("id,venue_name,capacity\nv1,The Tote,400\n")

        run("venues", "bulk-update", "--file", path, "--from-csv")

        expect(request.with(body: "---\nid: v1\n# venue_name: The Tote\ncapacity: 400\n")).to have_been_requested
      end

      it "reads a tourism_region_id column holding names as names" do
        request = stub_bulk_update
        id = "9f8e7d6c-5b4a-3928-1716-051423324150"
        path = file("venue_id,tourism_region_id\nv1,Melbourne\nv2,#{id}\n")

        run("venues", "bulk-update", "--file", path, "--from-csv")

        expect(request.with(body: "---\nid: v1\ntourism_region: Melbourne\n---\nid: v2\ntourism_region_id: #{id}\n"))
          .to have_been_requested
      end
    end
  end

  describe "help" do
    it "lists both commands" do
      LmlAdmin::CLI.new(["help"], output: LmlAdmin::Output.new(io: @io)).run

      expect(@io.string).to include("lml venues export", "lml venues bulk-update")
    end
  end
end
