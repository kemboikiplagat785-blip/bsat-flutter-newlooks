# Firebase creates its components (Crashlytics, Messaging, Installations ...)
# by reflection through their no-argument constructors. R8 in Android Gradle
# Plugin 9 removes those constructors, and Firebase then logs
# "NoSuchMethodException: ...Registrar.<init>" and starts without them.
-keep class * implements com.google.firebase.components.ComponentRegistrar {
    public <init>();
}
