import Testing
@testable import Piko

struct FileSortTests {
    private func file(_ name: String, size: Int64 = 0, date: String = "", folder: Bool = false, id: UInt32) -> MTPFile {
        MTPFile(size: size, isFolder: folder, dateAdded: date, name: name, path: "/" + name, parentPath: "/",
            fileExtension: "", parentID: 0, id: id)
    }

    private var sample: [MTPFile] {
        [
            file("b.jpg", size: 300, date: "20240301T100000", id: 1),
            file("a.jpg", size: 100, date: "2024-05-01T09:00:00", id: 2),
            file("Photos", folder: true, id: 3),
            file("c.jpg", size: 100, date: "", id: 4),
            file("DCIM", folder: true, id: 5),
        ]
    }

    private func names(_ sort: FileSort) -> [String] { sample.sorted(by: sort.inOrder).map(\.name) }

    @Test func foldersStayFirstWhateverTheColumn() {
        #expect(names(FileSort()) == ["DCIM", "Photos", "a.jpg", "b.jpg", "c.jpg"])
        #expect(names(FileSort(key: .name, ascending: false)) == ["Photos", "DCIM", "c.jpg", "b.jpg", "a.jpg"])
    }

    @Test func sizeTiesFallBackToTheName() {
        #expect(names(FileSort(key: .size)) == ["DCIM", "Photos", "a.jpg", "c.jpg", "b.jpg"])
        #expect(names(FileSort(key: .size, ascending: false)) == ["Photos", "DCIM", "b.jpg", "c.jpg", "a.jpg"])
    }

    @Test func datesInEitherDeviceFormatSortTogetherAndMissingOnesCountAsOldest() {
        #expect(names(FileSort(key: .date)) == ["DCIM", "Photos", "c.jpg", "b.jpg", "a.jpg"])
        #expect(names(FileSort(key: .date, ascending: false)).suffix(3) == ["a.jpg", "b.jpg", "c.jpg"])
    }
}
