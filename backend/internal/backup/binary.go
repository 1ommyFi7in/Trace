package backup

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
)

const (
	binaryMagic  = "TRCEBKP\x00"
	binaryFormat = 2
	headerSize   = 24
	pgMagic      = "PGDMP"
)

// V2 is a single big-endian frame. The final checksum covers the original
// bytes including the header and JSON, independent of manifest serialization.
func readBinary(ctx context.Context, f *os.File, size int64, dst *os.File, expected string, maxSchema int) (Inspection, error) {
	digest := sha256.New()
	body := io.TeeReader(f, digest)
	var header [headerSize]byte
	if _, err := io.ReadFull(body, header[:]); err != nil ||
		string(header[:8]) != binaryMagic || binary.BigEndian.Uint16(header[8:10]) != binaryFormat ||
		binary.BigEndian.Uint16(header[10:12]) != 0 {
		return Inspection{}, ErrArchive
	}
	manifestSize := binary.BigEndian.Uint32(header[12:16])
	dumpSize := binary.BigEndian.Uint64(header[16:24])
	// Reject oversized fields before any conversion, addition or allocation.
	if manifestSize == 0 || manifestSize > MaxManifest || dumpSize < uint64(len(pgMagic)) || dumpSize > MaxDump ||
		size != headerSize+int64(manifestSize)+int64(dumpSize)+sha256.Size {
		return Inspection{}, ErrArchive
	}
	data := make([]byte, manifestSize)
	if _, err := io.ReadFull(body, data); err != nil {
		return Inspection{}, ErrArchive
	}
	m, err := parseManifest(data, maxSchema, binaryFormat)
	if err != nil {
		return Inspection{}, err
	}
	dump := bufio.NewReader(io.LimitReader(body, int64(dumpSize)))
	if magic, err := dump.Peek(len(pgMagic)); err != nil || string(magic) != pgMagic {
		return Inspection{}, ErrArchive
	}
	result, err := verifyDump(ctx, dump, dumpSize, dst, m, expected)
	if err != nil {
		return Inspection{}, err
	}
	var trailer [sha256.Size]byte
	if _, err := io.ReadFull(f, trailer[:]); err != nil || !bytes.Equal(trailer[:], digest.Sum(nil)) {
		return Inspection{}, ErrArchive
	}
	// The input could have grown since Stat.
	var extra [1]byte
	if n, err := f.Read(extra[:]); n != 0 || err != io.EOF {
		return Inspection{}, ErrArchive
	}
	return result, nil
}

func writeArchive(ctx context.Context, dst, dump *os.File, m Manifest) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	info, err := dump.Stat()
	if err != nil {
		return err
	}
	if info.Size() < int64(len(pgMagic)) || info.Size() > MaxDump {
		return ErrLimit
	}
	data, err := json.Marshal(m)
	if err != nil {
		return err
	}
	if len(data) > MaxManifest || !m.valid(binaryFormat) {
		return ErrArchive
	}
	var header [headerSize]byte
	copy(header[:8], binaryMagic)
	binary.BigEndian.PutUint16(header[8:10], binaryFormat)
	// Bytes 10:12 are reserved flags, currently zero.
	binary.BigEndian.PutUint32(header[12:16], uint32(len(data)))
	binary.BigEndian.PutUint64(header[16:24], uint64(info.Size()))

	digest := sha256.New()
	body := io.MultiWriter(dst, digest)
	if _, err := body.Write(header[:]); err != nil {
		return err
	}
	if _, err := body.Write(data); err != nil {
		return err
	}
	if _, err := dump.Seek(0, io.SeekStart); err != nil {
		return err
	}
	out := &limitedWriter{ctx: ctx, out: body, remaining: info.Size()}
	if _, err := io.Copy(out, dump); err != nil {
		return err
	}
	if out.remaining != 0 {
		return ErrArchive
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	_, err = dst.Write(digest.Sum(nil))
	return err
}
