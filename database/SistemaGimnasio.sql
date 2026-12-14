/*
===========================================================
 Gym System
 Base de Datos: SistemaGimnasio

 Autor: Angel Rodriguez || AetherAngell

 Descripción:
 Script para crear la base de datos del sistema de gimnasio.


 Compatible con:
 - SQL Server Express
 - SQL Server 2019+

===========================================================
*/

USE master;
GO

IF DB_ID('SistemaGimnasio') IS NULL
BEGIN
    CREATE DATABASE SistemaGimnasio;
END
GO

USE SistemaGimnasio;
GO

/*==========================================================
  TABLA: Membresias
==========================================================*/

CREATE TABLE dbo.Membresias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    duracion INT NOT NULL,

    precio DECIMAL(10,2) NOT NULL,

    unidadDuracion NVARCHAR(20) NOT NULL,

    activa BIT NOT NULL
        CONSTRAINT DF_Membresias_Activa
        DEFAULT (1),

    fechaRetiro DATETIME NULL,

    CONSTRAINT CK_Membresias_Activa_FechaRetiro
        CHECK (activa = 0 OR fechaRetiro IS NULL)
);
GO


/*==========================================================
  TABLA: Miembros
==========================================================*/

CREATE TABLE dbo.Miembros
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    telefono NVARCHAR(20) NULL,

    direccion NVARCHAR(200) NULL,

    edad INT NULL,

    estado NVARCHAR(20) NULL
        CONSTRAINT DF_Miembros_Estado
        DEFAULT('Activo'),

    fechaRegistro DATETIME NOT NULL,

    fechaInicio DATETIME NULL,

    fechaFin DATETIME NULL,

    idMembresia BIGINT NULL,

    huella NVARCHAR(MAX) NULL
);
GO


/*==========================================================
  TABLA: Pagos
==========================================================*/

CREATE TABLE dbo.Pagos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    IdMembresia BIGINT NOT NULL,

    Fecha DATETIME NOT NULL,

    Monto DECIMAL(10,2) NOT NULL
);
GO


/*==========================================================
  TABLA: Visitas
==========================================================*/

CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    fecha DATETIME NOT NULL,

    precio DECIMAL(10,2) NOT NULL
);
GO


/*==========================================================
  FOREIGN KEYS
==========================================================*/

ALTER TABLE dbo.Miembros
ADD CONSTRAINT FK_Miembro_Membresia
FOREIGN KEY(idMembresia)
REFERENCES dbo.Membresias(id);
GO


ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Membresia
FOREIGN KEY(IdMembresia)
REFERENCES dbo.Membresias(id)
ON DELETE NO ACTION;
GO
