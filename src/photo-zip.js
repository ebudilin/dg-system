'use strict';

const fs = require('node:fs');

// ZIP with stored entries. JPEG and WebP files are already compressed.
const crcTable = Uint32Array.from({ length: 256 }, (_, value) => {
  for (let bit = 0; bit < 8; bit++) value = (value >>> 1) ^ ((value & 1) ? 0xedb88320 : 0);
  return value;
});
const flags = 0x0808; // UTF-8 filenames and a data descriptor after each file.

async function* photoZip(entries) {
  const directory = [];
  let offset = 0;
  for (const { path, name, size } of entries) {
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(flags, 6);
    local.writeUInt16LE(33, 12); // 1980-01-01, the earliest DOS date.
    local.writeUInt16LE(name.length, 26);
    yield local;
    yield name;

    let crc = 0xffffffff;
    let bytes = 0;
    for await (const chunk of fs.createReadStream(path)) {
      bytes += chunk.length;
      for (const byte of chunk) crc = (crc >>> 8) ^ crcTable[(crc ^ byte) & 0xff];
      yield chunk;
    }
    if (bytes !== size) throw new Error('Photo size changed while exporting.');
    const descriptor = Buffer.alloc(16);
    descriptor.writeUInt32LE(0x08074b50, 0);
    descriptor.writeUInt32LE((crc ^ 0xffffffff) >>> 0, 4);
    descriptor.writeUInt32LE(size, 8);
    descriptor.writeUInt32LE(size, 12);
    yield descriptor;

    const entry = Buffer.alloc(46);
    entry.writeUInt32LE(0x02014b50, 0);
    entry.writeUInt16LE(20, 4);
    entry.writeUInt16LE(20, 6);
    entry.writeUInt16LE(flags, 8);
    entry.writeUInt16LE(33, 14);
    descriptor.copy(entry, 16, 4);
    entry.writeUInt16LE(name.length, 28);
    entry.writeUInt32LE(offset, 42);
    directory.push(entry, name);
    offset += local.length + name.length + size + descriptor.length;
  }

  yield* directory;
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(directory.reduce((sum, buffer) => sum + buffer.length, 0), 12);
  end.writeUInt32LE(offset, 16);
  yield end;
}

module.exports = photoZip;
