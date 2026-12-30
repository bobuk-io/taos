import groovy.json.JsonSlurper

/** What the app needs of a Firebase `google-services.json` to start Firebase itself (README "Push"). */
data class TaoGoogleServices(val projectId: String, val appId: String, val apiKey: String, val senderId: String)

/**
 * The Firebase app registered for [packageName] in a `google-services.json`, read here instead of by
 * the google-services plugin so the file never has to be in the repository.
 */
fun taoGoogleServices(json: String, packageName: String): TaoGoogleServices {
    fun Any?.field(name: String): Any? = (this as? Map<*, *>)?.get(name)
    fun Any?.text(name: String): String =
        (field(name) as? String)?.takeIf(String::isNotBlank) ?: error("google-services.json has no $name")
    val root = JsonSlurper().parseText(json)
    val client = (root.field("client") as? List<*>).orEmpty()
        .firstOrNull { it.field("client_info").field("android_client_info").field("package_name") == packageName }
        ?: error("google-services.json has no Android app $packageName")
    val project = root.field("project_info")
    return TaoGoogleServices(
        projectId = project.text("project_id"),
        appId = client.field("client_info").text("mobilesdk_app_id"),
        apiKey = (client.field("api_key") as? List<*>)?.firstOrNull().text("current_key"),
        senderId = project.text("project_number")
    )
}
