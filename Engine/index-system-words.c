// Build-time SQLite indexer for compiled simplified Rime dictionary tables.
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int index_table(sqlite3 *db, const char *path, int mask) {
    FILE *file = fopen(path, "r");
    if (!file) return 0;
    sqlite3_stmt *insert = NULL;
    const char *sql = "INSERT INTO system_words VALUES(?,?,?) ON CONFLICT(code,term)"
                      " DO UPDATE SET dictionaries=dictionaries|excluded.dictionaries";
    int ok = sqlite3_prepare_v2(db, sql, -1, &insert, NULL) == SQLITE_OK;
    char *line = NULL;
    size_t capacity = 0, words = 0;
    while (ok && getline(&line, &capacity, file) >= 0) {
        char *reading = strchr(line, '\t');
        if (!reading) continue;
        *reading++ = '\0';
        reading[strcspn(reading, "\t\r\n")] = '\0';
        size_t n = 0;
        for (const char *p = reading; *p; ++p)
            if (*p != ' ') reading[n++] = *p;
        reading[n] = '\0';
        if (!line[0] || !reading[0]) continue;
        ok = sqlite3_bind_text(insert, 1, reading, -1, SQLITE_TRANSIENT) == SQLITE_OK &&
             sqlite3_bind_text(insert, 2, line, -1, SQLITE_TRANSIENT) == SQLITE_OK &&
             sqlite3_bind_int(insert, 3, mask) == SQLITE_OK &&
             sqlite3_step(insert) == SQLITE_DONE && sqlite3_reset(insert) == SQLITE_OK;
        words++;
    }
    if (!ok) fprintf(stderr, "Failed to index a term in %s: %s\n", path, sqlite3_errmsg(db));
    ok = ok && !ferror(file) && words > 0;
    sqlite3_finalize(insert);
    free(line);
    fclose(file);
    return ok;
}

int main(int argc, char **argv) {
    if (argc != 3) return 1;
    sqlite3 *db = NULL;
    int ok = sqlite3_open(argv[1], &db) == SQLITE_OK &&
             sqlite3_exec(db, "BEGIN; CREATE TABLE system_words(code TEXT NOT NULL,term TEXT NOT NULL,"
                               "dictionaries INTEGER NOT NULL,PRIMARY KEY(code,term)) WITHOUT ROWID",
                          NULL, NULL, NULL) == SQLITE_OK &&
             index_table(db, argv[2], 2) &&
             sqlite3_exec(db, "COMMIT; VACUUM", NULL, NULL, NULL) == SQLITE_OK;
    sqlite3_close(db);
    return ok ? 0 : 1;
}
