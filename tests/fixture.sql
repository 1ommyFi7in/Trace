INSERT INTO people(id,name) VALUES ('00000000-0000-4000-8000-000000000001','Тестовый участник');
INSERT INTO projects(id,title,lead_id) SELECT '00000000-0000-4000-8000-000000000002','Проект №1',id FROM people;
INSERT INTO entries(kind,body,project_id,owner_id,follow_up_at)
 SELECT 'waiting','Проверить контракт 🗂',p.id,p.lead_id,'2027-01-03T09:00:00+03' FROM projects p;
INSERT INTO participants SELECT id,owner_id FROM entries;
INSERT INTO attachments(entry_id,filename,content_type,content)
 SELECT id,'пример.txt','application/octet-stream',decode('00ff42','hex') FROM entries;
INSERT INTO preferences VALUES ('appearance','"dark"');
