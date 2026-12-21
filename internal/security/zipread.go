package security

import (
	"archive/zip"
	"errors"
	"fmt"
	"io"
)

// Zip-bomb limits for uploaded archives (course packages, QTI bundles).
//
// archive/zip fails any read that produces more bytes than an entry's header
// declares (ErrFormat), so the declared sizes checked here bind: a crafted
// header cannot under-report and then inflate past it.
const (
	// MaxZipEntryBytes caps one entry read whole into memory. Course package
	// XML and HTML run from kilobytes to a few megabytes; media is streamed,
	// not read whole.
	MaxZipEntryBytes int64 = 64 << 20

	// maxZipExpansionRatio caps the archive's total uncompressed size at this
	// multiple of its compressed size. Real packages are mostly media
	// (barely compressible) and text (about 5-20x); bombs run 1000x and up.
	maxZipExpansionRatio = 100

	// zipExpansionFloor lets a tiny archive expand to at least this much, so
	// a small, highly compressible package is never refused.
	zipExpansionFloor int64 = 64 << 20
)

// ErrZipTooLarge is returned for an archive or entry over the limits above.
var ErrZipTooLarge = errors.New("archive expands beyond the allowed size")

// CheckZipExpansion refuses an archive whose entries declare more
// uncompressed bytes in total than maxZipExpansionRatio times archiveSize
// (the zip file's size on disk), or than zipExpansionFloor if that is more.
func CheckZipExpansion(files []*zip.File, archiveSize int64) error {
	limit := zipExpansionFloor
	if archiveSize > 0 && archiveSize < (1<<62)/maxZipExpansionRatio {
		if r := archiveSize * maxZipExpansionRatio; r > limit {
			limit = r
		}
	}
	// Compare each entry with the room left rather than adding first: a
	// zip64 header can declare any size, and a sum that wraps past 2^64
	// would reset the total and let the archive through.
	room := uint64(limit) // #nosec G115 -- limit is positive
	for _, f := range files {
		if f.UncompressedSize64 > room {
			return fmt.Errorf("%w: more than %d bytes uncompressed from a %d-byte archive", ErrZipTooLarge, limit, archiveSize)
		}
		room -= f.UncompressedSize64
	}
	return nil
}

// ReadZipEntry reads one zip entry whole, refusing it if it is, or declares
// itself, larger than limit bytes.
func ReadZipEntry(f *zip.File, limit int64) ([]byte, error) {
	if limit <= 0 || f.UncompressedSize64 > uint64(limit) {
		return nil, fmt.Errorf("%w: %q is %d bytes", ErrZipTooLarge, f.Name, f.UncompressedSize64)
	}
	rc, err := f.Open()
	if err != nil {
		return nil, err
	}
	defer func() { _ = rc.Close() }()
	data, err := io.ReadAll(io.LimitReader(rc, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("%w: %q is over %d bytes", ErrZipTooLarge, f.Name, limit)
	}
	return data, nil
}
