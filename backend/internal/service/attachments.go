package service

import (
	"context"
	"errors"
	"path/filepath"

	"local/trace/internal/attachments"
	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func (s *Service) attachments(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	result, err := s.attachmentRequest(ctx, request)
	switch {
	case errors.Is(err, errFileIO):
		return nil, &rpc.Error{Code: "IO", Message: "Не удалось прочитать или сохранить файл."}, false
	case errors.Is(err, attachments.ErrName):
		return nil, &rpc.Error{Code: "VALIDATION", Message: "Недопустимое имя файла или каталог."}, false
	case errors.Is(err, attachments.ErrSize):
		return nil, &rpc.Error{Code: "VALIDATION", Message: "Размер вложения превышает 10 МиБ."}, false
	case errors.Is(err, attachments.ErrExists):
		return nil, &rpc.Error{Code: "CONFLICT", Message: "Файл назначения уже существует."}, false
	}
	return result, recordsProblem(err), false
}

func (s *Service) attachmentRequest(ctx context.Context, request rpc.Request) (any, error) {
	params := request.Params
	entry, ok := entryID(params["entryId"])
	private, valid := readPrivate(params)
	if !ok || !valid {
		return nil, store.ErrEntryInvalid
	}
	delete(params, "entryId")
	if request.Method == "attachments.list" {
		filter, err := directoryFilter(params, false)
		if err != nil || filter.IncludeArchived || params["includeArchived"] != nil {
			return nil, store.ErrEntryInvalid
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		items, err := store.ListAttachments(ctx, s.pool, entry, private, filter.After, filter.Limit)
		if err != nil {
			return nil, err
		}
		return paginateDirectory(items, filter.Limit-1, func(item store.Attachment) string { return item.ID })
	}
	id, ok := entryID(params["id"])
	if !ok {
		return nil, store.ErrEntryInvalid
	}
	delete(params, "id")
	if request.Method == "attachments.remove" {
		if len(params) != 0 {
			return nil, store.ErrEntryInvalid
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		err := store.RemoveAttachment(ctx, s.pool, entry, id, private)
		return map[string]bool{"removed": true}, err
	}

	var filename string
	if raw, exists := params["filename"]; exists {
		var valid bool
		filename, valid = stringField(raw)
		if !valid || !attachments.ValidName(filename) {
			return nil, attachments.ErrName
		}
		delete(params, "filename")
	}
	if len(params) != 1 {
		return nil, store.ErrEntryInvalid
	}
	switch request.Method {
	case "attachments.add":
		path, ok := stringField(params["path"])
		if !ok || !filepath.IsAbs(path) {
			return nil, attachments.ErrName
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		data, mediaType, err := attachments.Read(ctx, path)
		if err != nil {
			return nil, attachmentIO(err)
		}
		if filename == "" {
			filename = filepath.Base(path)
		}
		return store.AddAttachment(ctx, s.pool, store.Attachment{
			ID: id, EntryID: entry, Filename: filename, ContentType: mediaType,
		}, private, data)
	default: // attachments.save
		directory, ok := stringField(params["directory"])
		if !ok || !filepath.IsAbs(directory) {
			return nil, attachments.ErrName
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		sourceName, data, err := store.AttachmentContent(ctx, s.pool, entry, id, private)
		if err != nil {
			return nil, err
		}
		if filename == "" {
			filename = sourceName
		}
		path, err := attachments.Save(ctx, directory, filename, data)
		return map[string]string{"path": path}, attachmentIO(err)
	}
}

var errFileIO = errors.New("attachment file I/O")

func attachmentIO(err error) error {
	if err == nil || errors.Is(err, attachments.ErrName) || errors.Is(err, attachments.ErrSize) ||
		errors.Is(err, attachments.ErrExists) {
		return err
	}
	return errFileIO
}
