# UMUTCAN self-study LMS

A self-study platform with mentor follow-up.

- **Students:** exams on a digital answer sheet (marked by the server), video, reading and practice assignments, a study log, progress by topic with missing topics, and mentor notes.
- **Mentors:** classes with join codes, assignments, a student list with warning signs, suggestions to students, question analysis, and new passwords for their own students.
- **Admin:** everything a mentor sees, plus People: roles, mentor approvals, blocking and passwords.
- **Tracking:** books (PDF) and YouTube videos opened in the Library record the time on each page, and the minutes and progress for each video. Outside links opened from the site are counted.

## Set-up (once)

1. **Supabase:** create a project. Then Authentication → Sign In / Providers → Email → turn off **Confirm email**.
2. **Database:** SQL Editor → New query → paste `supabase/schema.sql` → Run. It is safe to re-run.
3. **Site:** in `index.html`, set `CFG.url` and `CFG.key` (the project URL and the **publishable** key; never the secret key).
4. **First account:** the first account created becomes the admin.

## Files

- `index.html` is the whole site. The brand name is set at the top of its script; the logo is the `#logo` symbol.
- `supabase/schema.sql` holds the tables (schema `lms`), the `public.lms_*` functions and the private `lms-books` storage bucket.
- The `lib/` folder holds supabase-js 2.45.4 (MIT) and PDF.js 3.11.174 (Apache-2.0).
