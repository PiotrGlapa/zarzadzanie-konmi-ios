// Zapis GPX 1.1 (MAP-06) — port testów `GpxWriterTest.kt` Androida 3.0.2: wynik parsujemy `XMLParser` z obsługą przestrzeni nazw,
// jak zrobiłby to odbiorca pliku. Teksty wzorcowe (`gpxEqualsAndroidForSameTrack`, tabele liczb, czasów i nazw) wygenerował kod
// Androida 3.0.2 (`GpxWriter`, `ZkTrack`) uruchomiony na tym samym `golden/zk-track/krotka.b64`.

import Foundation
import Testing
@testable import HorselyCore

// MARK: - Drzewo XML

private final class GpxNode {
    let namespace: String
    let name: String
    let attributes: [String: String]
    var children: [GpxNode] = []
    var text = ""

    init(namespace: String, name: String, attributes: [String: String]) {
        self.namespace = namespace
        self.name = name
        self.attributes = attributes
    }

    func elements(_ namespace: String, _ name: String) -> [GpxNode] {
        children.filter { $0.namespace == namespace && $0.name == name }
    }

    var childNames: [String] { children.map(\.name) }
}

private final class GpxTreeBuilder: NSObject, XMLParserDelegate {
    var root: GpxNode?
    var prefixes: [String: String] = [:]
    private var stack: [GpxNode] = []

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        prefixes[prefix] = namespaceURI
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let node = GpxNode(namespace: namespaceURI ?? "", name: elementName, attributes: attributeDict)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        stack.removeLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }
}

@Suite struct GpxWriterTests {
    private let gpxNs = "http://www.topografix.com/GPX/1/1"
    private let zkNs = "https://zarzadzanie-konmi/gpx/1"
    /// 2026-11-12T10:00:00Z.
    private let start: Int64 = 1_794_477_600_000

    private func point(_ offsetMs: Int64, lat: Double = 52.1234567, lon: Double = 21, alt: Double? = nil, cadence: Double? = nil) -> TrackPoint {
        TrackPoint(tMillis: start + offsetMs, lat: lat, lon: lon, altM: alt, speedMs: nil, hAccM: nil, cadence: cadence, intensity: nil)
    }

    private func segment(_ seq: Int, _ gait: Gait, _ from: Int, _ to: Int) -> GaitSegment {
        GaitSegment(seq: seq, gait: gait, startOffsetSeconds: from, endOffsetSeconds: to, distanceMeters: 10, avgSpeedKmh: 5, maxSpeedKmh: 6)
    }

    private func track(_ points: [TrackPoint], pauses: [Pause] = []) -> Track {
        Track(startedAtMillis: start, points: points, pauses: pauses)
    }

    private func render(_ track: Track, _ segments: [GaitSegment] = [], name: String = "Teren") throws -> String {
        String(decoding: try GpxWriter.write(track: track, segments: segments, name: name), as: UTF8.self)
    }

    private func parse(_ xml: String) throws -> GpxTreeBuilder {
        let builder = GpxTreeBuilder()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = builder
        try #require(parser.parse(), "niepoprawny XML: \(String(describing: parser.parserError))")
        return builder
    }

    private func root(_ xml: String) throws -> GpxNode { try #require(try parse(xml).root) }

    private func trksegs(_ xml: String) throws -> [GpxNode] {
        let trk = try root(xml).elements(gpxNs, "trk")
        try #require(trk.count == 1)
        return trk[0].elements(gpxNs, "trkseg")
    }

    private func gaits(_ points: [GpxNode]) -> [String] {
        points.flatMap { $0.elements(gpxNs, "extensions") }.flatMap { $0.elements(zkNs, "gait") }.map(\.text)
    }

    // MARK: - Dokument

    @Test func gpxIsValid11WithTimesAndElevation() throws {
        let ride = track([
            point(0, alt: 101.5), point(1000, alt: 102), point(2500, alt: 102.4, cadence: 98), point(3000, alt: 103),
        ])
        let xml = try render(ride, [segment(0, .walk, 0, 2), segment(1, .trot, 2, 4)])
        #expect(xml.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"))

        let document = try parse(xml)
        let gpx = try #require(document.root)
        #expect(gpx.name == "gpx")
        #expect(gpx.namespace == gpxNs)
        #expect(gpx.attributes["version"] == "1.1")
        #expect(gpx.attributes["creator"] == "Horsely")
        #expect(document.prefixes["zk"] == zkNs)

        let trk = try #require(gpx.elements(gpxNs, "trk").first)
        #expect(trk.elements(gpxNs, "name").map(\.text) == ["Teren"])
        let segments = trk.elements(gpxNs, "trkseg")
        try #require(segments.count == 1)
        let points = segments[0].elements(gpxNs, "trkpt")
        try #require(points.count == 4)

        #expect(points[0].attributes["lat"] == "52.1234567")
        #expect(points[0].attributes["lon"] == "21.0")
        #expect(points[0].childNames == ["ele", "time", "extensions"], "kolejność elementów wg schematu GPX 1.1")
        #expect(points[0].elements(gpxNs, "ele").map(\.text) == ["101.5"])
        #expect(points[0].elements(gpxNs, "time").map(\.text) == ["2026-11-12T10:00:00Z"])
        #expect(points[2].elements(gpxNs, "time").map(\.text) == ["2026-11-12T10:00:02.500Z"], "ułamek sekundy w zapisie xsd:dateTime")

        #expect(gaits(points) == ["Walk", "Walk", "Trot", "Trot"])
        let extensions = points.compactMap { $0.elements(gpxNs, "extensions").first }
        try #require(extensions.count == 4)
        #expect(extensions.map { $0.elements(zkNs, "cadence").count } == [0, 0, 1, 0], "rytm tylko w punkcie, który go ma")
        #expect(extensions[2].elements(zkNs, "cadence").map(\.text) == ["98.0"])
    }

    @Test func pauseSplitsTrkseg() throws {
        let ride = track(
            [
                point(0, lat: 52.0), point(1000, lat: 52.1),
                point(5000, lat: 52.15), // w środku pauzy — punkt nie istnieje
                point(10_000, lat: 52.2), point(11_000, lat: 52.3),
            ],
            pauses: [Pause(startMillis: start + 2000, endMillis: start + 10_000)]
        )

        let segments = try trksegs(try render(ride))

        try #require(segments.count == 2)
        #expect(segments[0].elements(gpxNs, "trkpt").map { $0.attributes["lat"] } == ["52.0", "52.1"])
        #expect(segments[1].elements(gpxNs, "trkpt").map { $0.attributes["lat"] } == ["52.2", "52.3"])
    }

    @Test func aPauseBetweenPointsWithNoPointInsideItAlsoSplitsTrkseg() throws {
        let ride = track(
            [point(0), point(1000), point(20_000), point(21_000)],
            pauses: [Pause(startMillis: start + 1000, endMillis: start + 20_000)]
        )

        #expect(try trksegs(try render(ride)).map { $0.elements(gpxNs, "trkpt").count } == [2, 2])
    }

    @Test func gaitAfterAPauseFollowsActiveTimeNotWallClock() throws {
        let ride = track(
            [point(0), point(1000), point(2000), point(10_000), point(11_000)],
            pauses: [Pause(startMillis: start + 2000, endMillis: start + 10_000)]
        )
        // Offsety odcinków liczone bez pauz: punkt po pauzie (czas ścienny 10 s) ma czas aktywny 2 s, czyli już kłus.
        let xml = try render(ride, [segment(0, .walk, 0, 2), segment(1, .trot, 2, 4)])

        #expect(gaits(try trksegs(xml).flatMap { $0.elements(gpxNs, "trkpt") }) == ["Walk", "Walk", "Trot", "Trot", "Trot"])
    }

    @Test func specialCharactersInTheNameAreEscaped() throws {
        let xml = try render(track([point(0), point(1000)]), name: "Teren <a> & \"b\" 'c' \u{1}ż")

        #expect(!xml.contains("<a>"))
        #expect(xml.contains("&lt;a&gt; &amp; &quot;b&quot; &apos;c&apos;"))
        let name = try root(xml).elements(gpxNs, "trk").first?.elements(gpxNs, "name").first?.text
        #expect(name == "Teren <a> & \"b\" 'c' ż", "znak sterujący usunięty, reszta wraca bez zmian")
    }

    @Test func noEleElementWhenAltitudeIsMissing() throws {
        let ride = track([point(0, alt: nil), point(1000, alt: 12.3), point(2000, alt: .nan, cadence: .infinity)])

        let points = try trksegs(try render(ride))[0].elements(gpxNs, "trkpt")

        #expect(points.map(\.childNames) == [["time"], ["ele", "time"], ["time"]])
    }

    @Test func aRouteWithASinglePointIsStillAValidGpxAndAnEmptyOneIsRefused() throws {
        #expect(try trksegs(try render(track([point(0, alt: 5)])))[0].elements(gpxNs, "trkpt").count == 1)

        #expect(throws: GpxError.self) { try render(track([])) }
    }

    @Test func outOfRangeCoordinatesAreRefused() {
        #expect(throws: GpxError.self) { try render(track([point(0, lat: 91)])) }
        #expect(throws: GpxError.self) { try render(track([point(0, lon: .nan)])) }
        #expect(throws: GpxError.self) { try render(track([point(0, lon: -180.5)])) }
    }

    @Test func numbersUseADecimalPointAndNeverScientificNotation() throws {
        let xml = try render(track([point(0, lat: 0.00001, lon: -0.5, alt: 1_234_567.5, cadence: 98), point(1000)]))

        let first = try trksegs(xml)[0].elements(gpxNs, "trkpt")[0]
        #expect(first.attributes["lat"] == "0.000010")
        #expect(first.attributes["lon"] == "-0.5")
        #expect(first.elements(gpxNs, "ele").map(\.text) == ["1234567.5"])
        #expect(!xml.contains(",5"))
        #expect(!xml.contains("E-") && !xml.contains("e-0"))
    }

    @Test func utf8OutputKeepsPolishLetters() throws {
        let xml = try render(track([point(0), point(1000)]), name: "Jazda ze Źrebakiem — łąka")

        #expect(try root(xml).elements(gpxNs, "trk").first?.elements(gpxNs, "name").first?.text == "Jazda ze Źrebakiem — łąka")
    }

    // MARK: - Zgodność z Androidem

    /// Ta sama trasa wzorcowa (`krotka.b64`, dwie pauzy, brak wysokości, ujemna długość) i te same odcinki dają ten sam tekst co
    /// `GpxWriter` Androida — bajt w bajt.
    @Test func gpxEqualsAndroidForSameTrack() throws {
        let golden = try Fixtures.string("golden/zk-track/krotka.b64").trimmingCharacters(in: .whitespacesAndNewlines)
        let ride = try ZkTrack.decode(try #require(Data(base64Encoded: golden)))

        // Odcinki podane nie po kolei; w nazwie wszystkie znaki wymagające ucieczki, emoji, znaki usuwane (U+0001, U+FFFE) i tabulator.
        let xml = try render(
            ride, [segment(1, .canter, 4, 6), segment(0, .trot, 2, 4)],
            name: "Grom · Teren <\"&'> 🐎 ż\u{1}\u{FFFE}\t · 2026-01-01"
        )

        let expected = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Horsely" xmlns="http://www.topografix.com/GPX/1/1" xmlns:zk="https://zarzadzanie-konmi/gpx/1">
          <trk>
            <name>Grom · Teren &lt;&quot;&amp;&apos;&gt; 🐎 ż\t · 2026-01-01</name>
            <trkseg>
              <trkpt lat="51.752" lon="-1.2577">
                <ele>101.3</ele>
                <time>2026-01-01T00:00:01Z</time>
              </trkpt>
              <trkpt lat="51.7520001" lon="-1.2576999">
                <ele>101.3</ele>
                <time>2026-01-01T00:00:02Z</time>
                <extensions><zk:gait>Trot</zk:gait></extensions>
              </trkpt>
            </trkseg>
            <trkseg>
              <trkpt lat="51.752002" lon="-1.257697">
                <ele>100.0</ele>
                <time>2026-01-01T00:00:04.500Z</time>
                <extensions><zk:gait>Trot</zk:gait><zk:cadence>87.3</zk:cadence></extensions>
              </trkpt>
            </trkseg>
            <trkseg>
              <trkpt lat="51.752004" lon="-1.257695">
                <ele>0.0</ele>
                <time>2026-01-01T00:00:06.500Z</time>
                <extensions><zk:gait>Canter</zk:gait></extensions>
              </trkpt>
            </trkseg>
          </trk>
        </gpx>

        """
        #expect(xml == expected)
    }

    /// `BigDecimal.valueOf(x).toPlainString()` z Androida.
    @Test(arguments: [
        (0.0, "0.0"), (-0.0, "0.0"), (1.0e-7, "0.00000010"), (-1.0e-7, "-0.00000010"), (1.5e-5, "0.000015"), (0.00001, "0.000010"),
        (0.001, "0.001"), (0.00099, "0.00099"), (0.0012345, "0.0012345"), (52.752, "52.752"), (-1.2577, "-1.2577"),
        (51.7520001, "51.7520001"), (1.0e7, "10000000"), (1.2345678e7, "12345678"), (1.23456789e8, "123456789"),
        (9_999_999.0, "9999999.0"), (100.0, "100.0"), (87.3, "87.3"), (-0.3, "-0.3"), (1_234_567.5, "1234567.5"),
        (1.0e21, "1000000000000000000000"), (1.5e-10, "0.00000000015"), (180.0, "180.0"), (-90.0, "-90.0"),
    ] as [(Double, String)])
    func numbersMatchAndroid(value: Double, expected: String) {
        #expect(GpxWriter.number(value) == expected)
    }

    /// `DateTimeFormatter.ISO_INSTANT.format(Instant.ofEpochMilli(x))` z Androida.
    @Test(arguments: [
        (Int64(0), "1970-01-01T00:00:00Z"), (-1, "1969-12-31T23:59:59.999Z"), (1, "1970-01-01T00:00:00.001Z"),
        (10, "1970-01-01T00:00:00.010Z"), (100, "1970-01-01T00:00:00.100Z"), (1000, "1970-01-01T00:00:01Z"),
        (1_767_225_600_000, "2026-01-01T00:00:00Z"), (1_767_225_600_050, "2026-01-01T00:00:00.050Z"),
        (1_767_225_604_500, "2026-01-01T00:00:04.500Z"), (951_782_400_000, "2000-02-29T00:00:00Z"),
        (4_102_444_799_999, "2099-12-31T23:59:59.999Z"), (-62_135_596_800_000, "0001-01-01T00:00:00Z"),
    ] as [(Int64, String)])
    func timesMatchAndroid(millis: Int64, expected: String) {
        #expect(GpxWriter.instant(millis) == expected)
    }

    // MARK: - Nazwa pliku

    private let date = LocalDate(year: 2026, month: 11, day: 12)!

    @Test func fileNameFromHorseDateAndType() {
        #expect(GpxWriter.fileName(horseName: "Grom", date: date, trainingType: "Teren") == "Grom_2026-11-12_Teren.gpx")
        #expect(
            GpxWriter.fileName(horseName: "Błyskawica Żółta", date: date, trainingType: "Ujeżdżenie i skoki")
                == "Błyskawica_Żółta_2026-11-12_Ujeżdżenie_i_skoki.gpx", "polskie litery zostają"
        )
        #expect(
            GpxWriter.fileName(horseName: "a/b\\c: d", date: date, trainingType: "x?y") == "a_b_c__d_2026-11-12_x_y.gpx",
            "znaki spoza liter, cyfr, _ i - zamieniane na _"
        )
        #expect(GpxWriter.fileName(horseName: "", date: date, trainingType: "  ") == "Kon_2026-11-12_Trening.gpx", "puste nazwy dostają zastępniki")
        #expect(GpxWriter.fileName(horseName: "Kon-2", date: date, trainingType: "Lonża 2") == "Kon-2_2026-11-12_Lonża_2.gpx", "myślnik i cyfry zostają")
    }

    /// Przypadki brzegowe z wynikami Androida: przycinanie jak `String.trim` Kotlina, znak spoza BMP to jeden `_`, litera z osobnym
    /// ogonkiem (U+0328), cyfry i liczby innych pism, limit 60 jednostek UTF-16.
    @Test(arguments: [
        ("  Błyskawica Żółta\u{A0}", "Błyskawica_Żółta"), ("Koń 🐎", "Koń__"), ("Ła\u{328}ka", "Ła_ka"), ("\u{85}x\u{85}", "_x_"),
        ("\u{1C}y\u{1F}", "y"), ("½ ② Ⅻ ٣", "½_②_Ⅻ_٣"), (".. ..", "_____"), ("\u{200B}z", "_z"),
        (String(repeating: "x", count: 70), String(repeating: "x", count: 60)),
    ])
    func fileNamesMatchAndroidForEdgeCharacters(horse: String, expected: String) {
        #expect(GpxWriter.fileName(horseName: horse, date: date, trainingType: "T") == "\(expected)_2026-11-12_T.gpx")
    }

    /// Android tnie po 60 jednostkach UTF-16 i może zostawić połówkę znaku spoza BMP; Swift takiej nie zapisze, więc znak odpada cały.
    @Test func fileNameNeverEndsWithHalfACharacter() {
        let horse = String(repeating: "ż", count: 59) + "\u{2000B}z"

        #expect(GpxWriter.fileName(horseName: horse, date: date, trainingType: "T") == String(repeating: "ż", count: 59) + "_2026-11-12_T.gpx")
    }
}
