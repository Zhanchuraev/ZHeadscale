package peerfeed

import "io"

// Old v1 publishers ignore this optional JSON field and return one v1 reply.
// The request type used by authorization and DNS remains unchanged.
type wireQuery struct {
	Request
	Paged bool `json:"paged,omitempty"`
}

type page struct {
	Reply
	Offset int `json:"offset,omitempty"`
	Total  int `json:"total,omitempty"`
}

// Split one already validated snapshot on one stream. Never re-read the
// catalog between pages or publish a partial v1 reply to an old reader.
func writeCatalog(w io.Writer, r Reply, paged bool) error {
	n := len(r.Lists)
	if n <= PageSize {
		return write(w, r, maxResponse)
	}
	if !paged || n > MaxLists || r.Version != 1 || len(r.IPv4) > 0 {
		return Err
	}
	for offset := 0; offset < n; offset += PageSize {
		part := r.Lists[offset:min(offset+PageSize, n)]
		frame := page{Reply{Version: 2, Source: r.Source, Lists: part}, offset, n}
		if err := write(w, frame, maxResponse); err != nil {
			return err
		}
	}
	return nil
}

func readCatalog(r io.Reader, target string, valid Valid, domain DomainCheck) (Reply, error) {
	// Bound *all* encoded frames, including a small allowance for headers.
	// Validate also checks the compact catalog itself after reassembly.
	stream := io.LimitReader(r, MaxCatalogBytes+1024*(MaxLists/PageSize))
	result := Reply{Version: 1, Source: target}
	total := 0
	for {
		var part page
		if read(stream, &part, maxResponse) != nil || part.Source != target || len(part.IPv4) != 0 || part.Offset != len(result.Lists) {
			return Reply{}, Err
		}
		if part.Version == 1 {
			if total != 0 || part.Total != 0 || len(part.Lists) > PageSize {
				return Reply{}, Err
			}
			result.Lists = part.Lists
			break
		}
		if part.Version != 2 || part.Total <= PageSize || part.Total > MaxLists ||
			(total != 0 && part.Total != total) || len(part.Lists) != min(PageSize, part.Total-part.Offset) {
			return Reply{}, Err
		}
		total = part.Total
		result.Lists = append(result.Lists, part.Lists...)
		if len(result.Lists) == total {
			break
		}
	}
	// In particular, reject duplicate keys across a page boundary. An
	// incomplete or invalid stream never reaches routing or split DNS.
	if Validate(result.Lists, valid, domain) != nil {
		return Reply{}, Err
	}
	return result, nil
}
