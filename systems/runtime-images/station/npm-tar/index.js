'use strict'

// The tar 7 API that npm 11 calls (pacote, libnpmdiff, node-gyp, `npm pack`,
// `npm stage download`), on the tar 8 package in ./node_modules/tar. tar 8 is
// the release line with the fixes. npm reaches only these forms:
//
// - `x(options)` / `extract(options)`: a writable stream that ends with 'end'
//   after the extraction finished, or a promise with `file`.
// - `c(options, files)` / `create(options, files)`: a readable stream with
//   `concat()`.
// - `t(options)` / `list(options)`: a stream that reads its input on `end()`,
//   synchronously, as tar 7 did for a buffer. Entries have `concat()`, and
//   'data' and 'end' listeners that `onentry` attaches get the body before
//   `end()` returns.
//
// tar 8 takes the tar 7 option names, and `filter` may change `entry.path`
// and `entry.mode` (extract) and `stat.mode` (create) as in tar 7.

const { EventEmitter } = require('node:events')
const { readFileSync } = require('node:fs')
const { resolve } = require('node:path')
const { PassThrough, Readable, Writable } = require('node:stream')
const tar = require('tar')

const split = (files, cb) =>
  typeof files === 'function' ? [undefined, files] : [files, cb]

const settle = (promise, cb) => {
  if (typeof cb !== 'function') return promise
  promise.then(() => cb(), cb)
  return promise
}

const unsupported = name => {
  throw new TypeError(`tar ${name}: this form of the tar 7 API is not supported`)
}

const extract = (options = {}, maybeFiles, maybeCb) => {
  const [files, cb] = split(maybeFiles, maybeCb)
  if (options.sync) unsupported('extract({ sync })')
  if (options.file || options.f) return settle(tar.extract(options, files), cb)

  const input = new PassThrough()
  const done = tar.extract({ ...options, input }, files)
  const sink = new Writable({
    write (chunk, encoding, next) {
      if (input.write(chunk, encoding)) next()
      else input.once('drain', next)
    },
    final (next) {
      input.end()
      done.then(() => next(), next)
    },
    destroy (error, next) {
      input.destroy()
      next(error)
    },
  })
  done.catch(error => sink.destroy(error))
  // tar 7 emitted 'end' when the entries were written; pacote waits for it.
  sink.once('finish', () => sink.emit('end'))
  return sink
}

const create = (options = {}, files = [], cb) => {
  if (options.sync) unsupported('create({ sync })')
  if (options.file || options.f) return settle(tar.create(options, files), cb)
  const stream = Readable.fromWeb(tar.create(options, files))
  stream.concat = () => new Promise((resolve, reject) => {
    const chunks = []
    stream.on('data', chunk => chunks.push(Buffer.from(chunk)))
    stream.once('end', () => resolve(Buffer.concat(chunks)))
    stream.once('error', reject)
  })
  return stream
}

// A tar 7 ReadEntry over a tar 8 ReadEntrySync: the body is read at most once,
// while the reader is still at this entry.
const syncEntry = source => {
  const entry = new EventEmitter()
  for (const key of ['path', 'type', 'size', 'mode', 'mtime', 'atime', 'ctime', 'uid', 'gid',
    'uname', 'gname', 'linkpath', 'header']) {
    entry[key] = source[key]
  }
  let body
  entry.read = () => (body ??= Buffer.from(source.bytes()))
  entry.concat = () => Promise.resolve(entry.read())
  entry.resume = () => entry
  return entry
}

const flush = entry => {
  if (entry.listenerCount('data') > 0) entry.emit('data', entry.read())
  entry.emit('end')
}

// tar 7 read a buffer given to `end()` synchronously, and npm reads its
// results right after `end()`. The entries are visited here in that order:
// `filter`, then `onentry`, each while the reader is at the entry, so both
// can read the body.
const visitAll = (input, { filter, onentry, onReadEntry, onEntry }) => {
  const visit = onEntry || onReadEntry || onentry
  for (const source of tar.entriesSync(input)) {
    const entry = syncEntry(source)
    if (filter && !filter(entry.path, entry)) continue
    if (visit) {
      visit(entry)
      flush(entry)
    }
  }
}

const list = (options = {}, maybeFiles, maybeCb) => {
  const [files, cb] = split(maybeFiles, maybeCb)
  if (files !== undefined && [].concat(files).length > 0) unsupported('list(options, files)')
  const file = options.file || options.f
  if (file) {
    const run = () => visitAll(readFileSync(resolve(options.cwd || options.C || '.', file)), options)
    if (options.sync) return run()
    return settle(Promise.resolve().then(run), cb)
  }

  const chunks = []
  const stream = new EventEmitter()
  stream.writable = true
  stream.write = chunk => {
    chunks.push(Buffer.from(chunk))
    return true
  }
  stream.end = chunk => {
    if (chunk) stream.write(chunk)
    stream.writable = false
    try {
      visitAll(Buffer.concat(chunks), options)
    } catch (error) {
      stream.emit('error', error)
      return stream
    }
    stream.emit('finish')
    stream.emit('end')
    stream.emit('close')
    return stream
  }
  return stream
}

module.exports = {
  ...tar,
  x: extract,
  extract,
  c: create,
  create,
  t: list,
  list,
}
