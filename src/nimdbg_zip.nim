## A minimal ZIP writer (stored, no compression): enough to produce a .vsix
## without depending on an external `zip` program or library.

type ZipEntry* = tuple[name: string, data: string, mode: int]

proc crc32(data: string): uint32 =
  var table {.global.}: array[256, uint32]
  var ready {.global.} = false
  if not ready:
    for i in 0'u32 .. 255:
      var c = i
      for _ in 0 ..< 8:
        c = if (c and 1) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1
      table[i] = c
    ready = true
  result = 0xFFFFFFFF'u32
  for ch in data:
    result = table[(result xor uint32(ord(ch))) and 0xFF] xor (result shr 8)
  result = not result

proc le16(s: var string, v: int) =
  s.add chr(v and 0xFF)
  s.add chr((v shr 8) and 0xFF)

proc le32(s: var string, v: uint32) =
  for shift in [0, 8, 16, 24]: s.add chr(int((v shr shift) and 0xFF))

proc zipArchive*(entries: openArray[ZipEntry]): string =
  ## Returns the bytes of a ZIP archive holding `entries`.
  const dosDate = (1 shl 5) or 1   # 1980-01-01; timestamps are not interesting here
  var central = ""
  for e in entries:
    let offset = result.len.uint32
    let crc = crc32(e.data)
    result.le32 0x04034b50'u32          # local file header
    result.le16 20                      # version needed
    result.le16 0x0800                  # flags: UTF-8 names
    result.le16 0                       # method: stored
    result.le16 0
    result.le16 dosDate
    result.le32 crc
    result.le32 e.data.len.uint32
    result.le32 e.data.len.uint32
    result.le16 e.name.len
    result.le16 0
    result.add e.name
    result.add e.data

    central.le32 0x02014b50'u32         # central directory entry
    central.le16 (3 shl 8) or 20        # made on Unix, so the mode below counts
    central.le16 20
    central.le16 0x0800
    central.le16 0
    central.le16 0
    central.le16 dosDate
    central.le32 crc
    central.le32 e.data.len.uint32
    central.le32 e.data.len.uint32
    central.le16 e.name.len
    central.le16 0
    central.le16 0
    central.le16 0
    central.le16 0
    central.le32 uint32(e.mode) shl 16  # Unix permissions
    central.le32 offset
    central.add e.name
  let centralOffset = result.len.uint32
  result.add central
  result.le32 0x06054b50'u32            # end of central directory
  result.le16 0
  result.le16 0
  result.le16 entries.len
  result.le16 entries.len
  result.le32 central.len.uint32
  result.le32 centralOffset
  result.le16 0
