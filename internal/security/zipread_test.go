package security

import (
	"archive/zip"
	"bytes"
	"errors"
	"strings"
	"testing"
)

func buildZip(t *testing.T, entries map[string][]byte) (*zip.Reader, int64) {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for name, data := range entries {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	zr, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil {
		t.Fatal(err)
	}
	return zr, int64(buf.Len())
}

func TestReadZipEntry(t *testing.T) {
	zr, _ := buildZip(t, map[string][]byte{"a.xml": []byte("<a/>")})
	got, err := ReadZipEntry(zr.File[0], 1024)
	if err != nil || string(got) != "<a/>" {
		t.Fatalf("got %q, %v", got, err)
	}
	if _, err := ReadZipEntry(zr.File[0], 3); !errors.Is(err, ErrZipTooLarge) {
		t.Fatalf("entry over the limit: got %v, want ErrZipTooLarge", err)
	}
}

func TestCheckZipExpansion(t *testing.T) {
	small, size := buildZip(t, map[string][]byte{"a.xml": []byte("<a/>")})
	if err := CheckZipExpansion(small.File, size); err != nil {
		t.Fatalf("small archive refused: %v", err)
	}

	// 80 MiB of one byte compresses to well under 1 MiB: over the floor
	// and far over 100x, the shape of a zip bomb.
	bomb, size := buildZip(t, map[string][]byte{"bomb.xml": []byte(strings.Repeat("A", 80<<20))})
	if err := CheckZipExpansion(bomb.File, size); !errors.Is(err, ErrZipTooLarge) {
		t.Fatalf("bomb (%d bytes compressed) allowed: %v", size, err)
	}
}

// A zip64 header can declare any size. Sizes that sum past 2^64 must not
// wrap the running total back under the limit.
func TestCheckZipExpansionNoWrap(t *testing.T) {
	entry := func(name string, size uint64) *zip.File {
		return &zip.File{FileHeader: zip.FileHeader{Name: name, UncompressedSize64: size}}
	}
	files := []*zip.File{
		entry("a.xml", 60<<20),
		entry("reset/", ^uint64(0)-(60<<20)+1), // 2^64 - 60 MiB
		entry("b.xml", 60<<20),
	}
	if err := CheckZipExpansion(files, 1<<10); !errors.Is(err, ErrZipTooLarge) {
		t.Fatalf("wrapping sizes allowed: %v", err)
	}
}
