// 把 icons/ 下的 PNG 打包成 macOS 的 AppIcon.icns
// icns 格式：'icns' + 总长度(4B) + 若干 [类型(4B) + 条目长度(4B) + PNG 数据]
// 用法：node make-icon.js
const fs = require('fs');
const path = require('path');

const ENTRIES = [
  ['ic08', 'icon_256.png'],   // 256 × 256
  ['ic09', 'icon_512.png'],   // 512 × 512
  ['ic10', 'icon_1024.png']   // 512 × 512 @2x (1024)
];

const parts = [];
let total = 8;
for (const [type, file] of ENTRIES) {
  const data = fs.readFileSync(path.join(__dirname, 'icons', file));
  if (data.slice(1, 4).toString('ascii') !== 'PNG') {
    throw new Error('不是 PNG 文件：' + file);
  }
  const head = Buffer.alloc(8);
  head.write(type, 0, 4, 'ascii');
  head.writeUInt32BE(8 + data.length, 4);
  parts.push(head, data);
  total += 8 + data.length;
}

const header = Buffer.alloc(8);
header.write('icns', 0, 4, 'ascii');
header.writeUInt32BE(total, 4);
const out = path.join(__dirname, 'AppIcon.icns');
fs.writeFileSync(out, Buffer.concat([header, ...parts]));
console.log('已生成 AppIcon.icns (' + total + ' bytes, ' + ENTRIES.length + ' 个尺寸)');
