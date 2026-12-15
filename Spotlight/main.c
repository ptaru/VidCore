// CFPlugIn glue for the Spotlight importer, after Apple's Metadata Importer template:
// mdworker asks the factory for an MDImporterInterface and ImporterImportData calls Swift.

#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <CoreServices/CoreServices.h>
#include <stdlib.h>

// Implemented in Swift with @_cdecl.
extern Boolean VidCoreSpotlightImport(CFMutableDictionaryRef attributes, CFStringRef contentTypeUTI, CFStringRef pathToFile);

// Must match CFPlugInFactories in Support/SpotlightImporter.plist.
#define PLUGIN_ID "B7D5C0E2-6A1F-4E37-9C8B-2F4E5A6D7C81"

typedef struct {
    MDImporterInterfaceStruct *conduitInterface;
    CFUUIDRef factoryID;
    UInt32 refCount;
} ImporterType;

static HRESULT ImporterQueryInterface(void *thisInstance, REFIID iid, LPVOID *ppv);
static ULONG ImporterAddRef(void *thisInstance);
static ULONG ImporterRelease(void *thisInstance);
static Boolean ImporterImportData(void *thisInterface, CFMutableDictionaryRef attributes,
                                  CFStringRef contentTypeUTI, CFStringRef pathToFile);

static MDImporterInterfaceStruct importerInterfaceFunctionTable = {
    NULL,
    ImporterQueryInterface,
    ImporterAddRef,
    ImporterRelease,
    ImporterImportData,
};

static ImporterType *AllocImporter(CFUUIDRef factoryID) {
    ImporterType *instance = (ImporterType *)malloc(sizeof(ImporterType));
    if (instance == NULL) return NULL;
    instance->conduitInterface = &importerInterfaceFunctionTable;
    instance->factoryID = CFRetain(factoryID);
    CFPlugInAddInstanceForFactory(factoryID);
    instance->refCount = 1;
    return instance;
}

static void DeallocImporter(ImporterType *instance) {
    CFUUIDRef factoryID = instance->factoryID;
    free(instance);
    if (factoryID) {
        CFPlugInRemoveInstanceForFactory(factoryID);
        CFRelease(factoryID);
    }
}

static HRESULT ImporterQueryInterface(void *thisInstance, REFIID iid, LPVOID *ppv) {
    CFUUIDRef interfaceID = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, iid);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(interfaceID, kMDImporterInterfaceID) || CFEqual(interfaceID, IUnknownUUID)) {
        ((ImporterType *)thisInstance)->conduitInterface->AddRef(thisInstance);
        *ppv = thisInstance;
        result = S_OK;
    } else {
        *ppv = NULL;
    }
    CFRelease(interfaceID);
    return result;
}

static ULONG ImporterAddRef(void *thisInstance) {
    return ++((ImporterType *)thisInstance)->refCount;
}

static ULONG ImporterRelease(void *thisInstance) {
    ImporterType *instance = (ImporterType *)thisInstance;
    if (--instance->refCount == 0) {
        DeallocImporter(instance);
        return 0;
    }
    return instance->refCount;
}

static Boolean ImporterImportData(void *thisInterface, CFMutableDictionaryRef attributes,
                                  CFStringRef contentTypeUTI, CFStringRef pathToFile) {
    (void)thisInterface;
    return VidCoreSpotlightImport(attributes, contentTypeUTI, pathToFile);
}

// The factory function named in CFPlugInFactories.
void *VidCoreSpotlightImporterFactory(CFAllocatorRef allocator, CFUUIDRef typeID);
void *VidCoreSpotlightImporterFactory(CFAllocatorRef allocator, CFUUIDRef typeID) {
    (void)allocator;
    if (!CFEqual(typeID, kMDImporterTypeID)) return NULL;
    CFUUIDRef factoryID = CFUUIDCreateFromString(kCFAllocatorDefault, CFSTR(PLUGIN_ID));
    ImporterType *result = AllocImporter(factoryID);
    CFRelease(factoryID);
    return result;
}
