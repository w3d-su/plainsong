import Foundation

@inline(never)
func indexOfEdit(in source: String, location: Int, length: Int, fromEnd: Bool) -> String.Index {
    let units = source.utf16
    if fromEnd {
        return units.index(units.endIndex, offsetBy: location - length)
    }
    return units.index(units.startIndex, offsetBy: location)
}

let paragraph = "這是一行中文，測試文件末端輸入。\n"
for count in [2300, 23000] {
    let bytes = Array(String(repeating: paragraph, count: count).utf8)
    let length = paragraph.utf16.count * count
    for distance in [0, 1, 100] {
        for round in 0 ... 40 {
            for fromEnd in round.isMultiple(of: 2) ? [false, true] : [true, false] {
                let source = String(decoding: bytes, as: UTF8.self)
                let start = DispatchTime.now().uptimeNanoseconds
                let index = indexOfEdit(in: source, location: length - distance, length: length, fromEnd: fromEnd)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(index == source.index(source.endIndex, offsetBy: -distance))
                if round != 0 {
                    print(bytes.count, distance, fromEnd, elapsed)
                }
            }
        }
    }
}
