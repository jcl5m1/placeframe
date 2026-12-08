// Refuses to start Keycloak when the database was migrated by a newer Keycloak. Keycloak itself starts an older
// version on a newer schema without an error (tested: 26.3.5 on a database migrated to 26.8.2), and that is not
// supported. Run by the keycloak service's entrypoint before kc.sh; exit 1 stops the container start.
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.DriverManager;
import java.util.Arrays;

public class KeycloakVersionGuard {
    public static void main(String[] args) throws Exception {
        String server = Files.readString(Path.of("/opt/keycloak/version.txt")).replaceAll("[^0-9.]", "").trim();
        String url = System.getenv("KC_DB_URL");
        String database = null;
        try (var c = DriverManager.getConnection(url, System.getenv("KC_DB_USERNAME"), System.getenv("KC_DB_PASSWORD"));
             var s = c.createStatement()) {
            var tables = c.getMetaData().getTables(null, null, "migration_model", null);
            if (tables.next()) {
                var r = s.executeQuery("select version from migration_model order by update_time desc limit 1");
                if (r.next()) {
                    database = r.getString(1);
                }
            }
        }
        if (database == null) {
            System.out.println("keycloak version guard: empty database, server " + server);
            return;
        }
        if (compare(server, database) < 0) {
            System.err.println("keycloak version guard: REFUSED. The database was migrated by Keycloak " + database
                + ", this image is " + server + ". An older Keycloak must not run on a newer schema. Use the image "
                + database + " or newer (KEYCLOAK_IMAGE in .env.lock), or restore the database copy of the older version.");
            System.exit(1);
        }
        System.out.println("keycloak version guard: ok, server " + server + ", database " + database);
    }

    static int compare(String a, String b) {
        int[] x = Arrays.stream(a.split("\\.")).mapToInt(Integer::parseInt).toArray();
        int[] y = Arrays.stream(b.split("\\.")).mapToInt(Integer::parseInt).toArray();
        for (int i = 0; i < Math.max(x.length, y.length); i++) {
            int d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
            if (d != 0) {
                return d;
            }
        }
        return 0;
    }
}
