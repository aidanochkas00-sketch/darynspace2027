# DARYN SPACE — web app (React + TypeScript + Vite + Supabase)

Бұл — 1-кезең: кіру, рөлдер, SYNAQ (оқушы мен педагог).

## Іске қосу
1. Supabase жобасы: `daryn_space_schema.sql` файлын SQL Editor-де орындаңыз (Email-регистрацияны өшіріңіз).
2. Бастапқы мәліметтер (SQL Editor):
   ```sql
   insert into classes(name, grade) values ('8А', 8), ('8Ә', 8);
   insert into subjects(name) values ('Химия'), ('Математика'), ('Физика');
   ```
3. Authentication → Users: пайдаланушыларды қолмен қосыңыз (Auto Confirm). Рөл мен сыныпты тағайындау:
   ```sql
   update profiles set role='admin' where id='<uuid>';               -- әкімші
   update profiles set role='teacher', full_name='ФИО' where id='<uuid>';
   update profiles set full_name='ФИО', class_id=(select id from classes where name='8А') where id='<uuid>';  -- оқушы
   ```
4. Жергілікті: `cp .env.example .env`, URL мен anon-кілтті жазыңыз, `npm install`, `npm run dev`.
5. Netlify: репозиторийді қосыңыз, Environment variables-ке `VITE_SUPABASE_URL` және `VITE_SUPABASE_ANON_KEY` қосыңыз. `netlify.toml` дайын.

## Қауіпсіздік
Нақты шектеулер дерекқорда (RLS). Фронтенд тек мәзірді рөлге қарай көрсетеді.
Дұрыс жауаптар `question_keys` кестесінде, оқушыға ешқашан берілмейді; балл `finish_attempt` функциясында есептеледі.
