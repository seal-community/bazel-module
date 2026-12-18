package e2e;

import org.apache.commons.lang3.StringUtils;

public class Main {
  public static void main(String[] args) {
    System.out.println(StringUtils.capitalize("hello from java"));
    String marker = "META-INF/SEALED_BY_SEAL_STUB";
    boolean sealed = Main.class.getClassLoader().getResource(marker) != null;
    System.out.println("commons-lang3 sealed: " + sealed);
  }
}
