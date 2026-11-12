int registered_count(void);
static int count = 0;
__attribute__((constructor)) static void registration(void) { count = 1; }
int registered_count(void) { return count; }
